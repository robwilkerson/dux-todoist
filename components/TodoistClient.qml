// Reads open Todoist tasks due within a window of days, and completes them.
//
// The API token lives in the Secret Service (gnome-keyring, KWallet, KeePassXC)
// and is read through `secret-tool` on each refresh. It is held in memory only,
// never written to plugin settings. The task endpoints return only open tasks,
// so "incomplete only" needs no filtering here.

import QtQuick
import Quickshell.Io

Item {
    id: client

    // Days to show, counting today. 1 means today only. Overdue tasks are
    // always included, since `due before:` matches every earlier date.
    property int daysAhead: 1

    // "idle" | "loading" | "ready" | "noToken" | "noKeyring" | "noSecretTool" | "error"
    property string status: "idle"
    property string errorText: ""

    // Why the last refresh failed while a loaded list stayed up, or "".
    property string staleText: ""

    // True when the last request couldn't reach Todoist at all (no network or
    // timed out). Any response, even an HTTP error, clears it.
    property bool offline: false

    // True from a refresh request until its fetch settles, success or not.
    property bool busy: false

    // Plain objects: { id, content, date, time, recurring, priority }. `date`
    // is local YYYY-MM-DD; `time` is local HH:mm, or "" for an all-day task.
    property var tasks: []

    // Todoist's "Start of week" as a JS getDay() number (0 = Sunday), or -1
    // until read. Read with the account, once per token.
    property int weekStart: -1

    // The connected account's name, email, and avatar URL, or "" until read
    // or when it has none. Cleared when the token changes.
    property string accountName: ""
    property string accountEmail: ""
    property string avatarUrl: ""

    // The token the account fields were read with.
    property string userToken: ""

    readonly property string query: "due before: +" + daysAhead + " days"
    readonly property string apiBase: "https://api.todoist.com/api/v1"

    // Set by each refresh's keyring lookup, so completing a task doesn't wait
    // on the keyring. Memory only.
    property string token: ""

    // Reports the outcome of complete(). The caller decides when the task
    // leaves the list; the client doesn't touch `tasks` here.
    signal completed(string taskId, bool ok, string errorText)

    // A close timed out, so Todoist may or may not have applied it. The next
    // `refreshed` carries the server's answer.
    signal unconfirmed(string taskId)

    // A fetch succeeded and `tasks` now matches the server.
    signal refreshed

    // Reports the outcome of addTask(): "ok" with the parsed task title,
    // "failed" with a failureText() reason, or "unverified" when it timed out
    // and may have been created anyway.
    signal added(string outcome, string detail)

    // Bumped by every refresh request. A response only applies while its
    // generation is still current, so a slow older one can't land last.
    property int generation: 0

    // Coalesces bursts (a slider drag saves on every step) into one fetch.
    function refresh() {
        generation++;
        busy = true;
        debounce.restart();
    }

    // Closes the task in Todoist. A recurring task closes to its next
    // occurrence, which a later refresh picks up.
    function complete(taskId) {
        if (token === "") {
            completed(taskId, false, "No API token");
            return;
        }
        request("POST", apiBase + "/tasks/" + encodeURIComponent(taskId) + "/close", (status, text) => {
            if (status === client.timedOut) {
                client.unconfirmed(taskId);
                client.refresh();
                return;
            }
            const ok = status === 200 || status === 204;
            client.completed(taskId, ok, ok ? "" : client.failureText(status));
        });
    }

    // Creates a task from natural language ("Call mom tomorrow 5pm #Family"),
    // parsed by Todoist the same way its own quick add does. A refresh follows
    // either way: on success to place the task, on a timeout to show whether
    // it landed.
    function addTask(text) {
        if (token === "") {
            added("failed", "No API token");
            return;
        }
        request("POST", apiBase + "/tasks/quick", (status, body) => {
            if (status === client.timedOut) {
                client.added("unverified", "");
                client.refresh();
                return;
            }
            if (status !== 200) {
                client.added("failed", client.failureText(status));
                return;
            }
            let title = text;
            try {
                title = JSON.parse(body).content || text;
            } catch (e) {}
            client.added("ok", title);
            client.refresh();
        }, undefined, {
            text: text
        });
    }

    // Drops a task locally, for after the caller is done showing it.
    // A fetch still in flight may predate the close and would bring the task
    // back, so it's replaced by one that starts now.
    function removeLocal(taskId) {
        tasks = tasks.filter(t => t.id !== taskId);
        if (busy)
            refresh();
    }

    Timer {
        id: debounce
        interval: 400
        onTriggered: {
            if (lookup.running) {
                debounce.restart();
                return;
            }
            if (client.status !== "ready")
                client.status = "loading";
            lookup.running = true;
        }
    }

    SecretTool {
        id: lookup
        command: ["secret-tool", "lookup", "application", "dux-todoist"]

        stdout: StdioCollector {
            id: lookupOut
        }
        stderr: StdioCollector {
            id: lookupErr
        }

        // A refresh requested mid-lookup runs its own lookup next, so this
        // one's outcome is already stale.
        onNotFound: {
            if (debounce.running)
                return;
            client.busy = false;
            client.errorText = lookup.installHint;
            client.status = "noSecretTool";
        }

        onExited: exitCode => {
            if (debounce.running)
                return;
            client.token = exitCode === 0 ? lookupOut.text.trim() : "";
            if (client.token !== client.userToken) {
                client.userToken = client.token;
                client.accountName = "";
                client.accountEmail = "";
                client.avatarUrl = "";
                client.weekStart = -1;
            }
            if (client.token !== "") {
                if (client.weekStart < 0)
                    client.fetchUser();
                client.fetch(client.generation, null, []);
                return;
            }
            client.busy = false;
            // No match exits non-zero with nothing on stderr. Anything on
            // stderr means the Secret Service itself could not be reached.
            const err = lookupErr.text.trim();
            if (err !== "") {
                // Too raw for the popout, which says what to do instead.
                console.warn("todoist: keyring lookup failed: " + err);
                client.errorText = err;
                client.status = "noKeyring";
            } else {
                client.status = "noToken";
            }
        }
    }

    // Past this, a request is abandoned rather than left spinning; the next
    // open or Refresh tries again.
    readonly property int requestTimeoutMs: 5000

    // Statuses passed to onDone when a request times out, or when curl
    // couldn't be launched at all.
    readonly property int timedOut: -1
    readonly property int noCurl: -2

    // Each request runs its own curl, so no connection outlives it. Qt's
    // XMLHttpRequest pools one HTTP/2 connection, and once that goes dead
    // (logout, suspend, VPN toggle) every request hangs on it until TCP
    // gives up, which takes minutes (#36).
    Component {
        id: curlProcess
        Process {
            // A missing binary emits neither `started` nor `exited`, only
            // `runningChanged` to false, as in SecretTool.
            property bool launched: false
            readonly property alias output: out.text
            stdinEnabled: true
            stdout: StdioCollector {
                id: out
            }
        }
    }

    // A value as a quoted curl config string.
    function curlQuote(value) {
        return '"' + value.replace(/\\/g, "\\\\").replace(/"/g, '\\"').replace(/\n/g, "\\n").replace(/\r/g, "\\r") + '"';
    }

    // A fetch passes its generation, so a stale one can't flip `offline` after
    // a newer refresh got through. Other requests always report it. `body`,
    // when given, is sent as JSON.
    function request(method, url, onDone, gen, body) {
        // Config goes through stdin, so the token stays out of the process list.
        const config = ["url = " + curlQuote(url), "request = " + curlQuote(method), "header = " + curlQuote("Authorization: Bearer " + token)];
        if (body !== undefined)
            config.push("header = " + curlQuote("Content-Type: application/json"), "data-raw = " + curlQuote(JSON.stringify(body)));

        // The status code follows the body on its own last line. `-q`, which
        // only works first, skips ~/.curlrc, whose options could move or
        // reshape that output.
        const proc = curlProcess.createObject(client, {
            command: ["curl", "-q", "--silent", "--max-time", String(requestTimeoutMs / 1000), "--write-out", "\n%{http_code}", "--config", "-"]
        });
        const started = Date.now();
        const settle = (status, text) => {
            proc.destroy();
            // The popout's notice says only that something failed; the journal
            // says which request, how, and after how long.
            if (status < 200 || status >= 300)
                console.warn("todoist: " + method + " " + url.split("?")[0].replace(apiBase, "") + " failed: " + failureText(status) + " after " + (Date.now() - started) + "ms");
            if (gen === undefined || gen === client.generation)
                client.offline = status === 0 || status === timedOut;
            onDone(status, text);
        };
        proc.started.connect(() => {
            proc.launched = true;
            proc.write(config.join("\n") + "\n");
            proc.stdinEnabled = false;
        });
        proc.exited.connect(exitCode => {
            if (exitCode !== 0) {
                // 28 is curl's own timeout; anything else never got a response.
                settle(exitCode === 28 ? timedOut : 0, "");
                return;
            }
            const cut = proc.output.lastIndexOf("\n");
            settle(parseInt(proc.output.slice(cut + 1)) || 0, proc.output.slice(0, cut));
        });
        proc.runningChanged.connect(() => {
            if (!proc.running && !proc.launched)
                settle(noCurl, "");
        });
        proc.running = true;
    }

    function failureText(status) {
        if (status === timedOut)
            return "Timed out";
        if (status === noCurl)
            return "Couldn't run curl";
        return status === 0 ? "Network error" : "HTTP " + status;
    }

    function fetch(gen, cursor, acc) {
        let url = apiBase + "/tasks/filter?limit=200&query=" + encodeURIComponent(client.query);
        if (cursor)
            url += "&cursor=" + encodeURIComponent(cursor);

        request("GET", url, (status, text) => {
            // A newer refresh owns the list, the status, and busy now.
            if (gen !== client.generation)
                return;
            if (status !== 200) {
                client.fetchFailed(client.failureText(status));
                return;
            }
            let body;
            try {
                body = JSON.parse(text);
            } catch (e) {
                client.fetchFailed("Unreadable response");
                return;
            }
            const all = acc.concat((body.results || []).map(client.toTask));
            if (body.next_cursor) {
                client.fetch(gen, body.next_cursor, all);
                return;
            }
            all.sort(client.byDueThenPriority);
            client.tasks = all;
            client.staleText = "";
            client.status = "ready";
            client.refreshed();
            client.busy = false;
        }, gen);
    }

    // A failure leaves weekStart at -1, so the caller uses the locale's first
    // day and the next refresh tries again, unless a request is still out.
    property bool userPending: false

    function fetchUser() {
        if (userPending)
            return;
        userPending = true;
        const token = client.token;
        request("GET", apiBase + "/user", (status, text) => {
            client.userPending = false;
            // Read with a token that's since been replaced.
            if (token !== client.token)
                return;
            let user = {};
            if (status === 200) {
                try {
                    user = JSON.parse(text);
                } catch (e) {}
            }
            client.accountName = user.full_name || "";
            client.accountEmail = user.email || "";
            client.avatarUrl = user.avatar_medium || "";
            const day = user.start_day;
            // Todoist counts 1 = Monday through 7 = Sunday.
            if (day >= 1 && day <= 7)
                client.weekStart = day % 7;
            else
                console.warn("todoist: couldn't read Start of week (HTTP " + status + "); using the locale's first day");
        });
    }

    // With a list already loaded, a failed fetch keeps it and only says why
    // it may be out of date. With nothing loaded yet, the failure is the state.
    function fetchFailed(reason) {
        if (status === "ready")
            staleText = reason;
        else {
            errorText = reason;
            status = "error";
        }
        busy = false;
    }

    // Task names are Todoist markdown. Links (common from the browser
    // extension) keep their title and bold keeps its text; the rest is rare
    // enough to show as typed.
    function plainText(content) {
        // One level of parentheses inside the URL, as in Wikipedia links.
        return content.replace(/\[([^\]]*)\]\((?:[^()]|\([^()]*\))*\)/g, "$1").replace(/\*\*(.+?)\*\*/g, "$1");
    }

    function toTask(t) {
        // All-day dues are a bare date. Timed dues add a floating time, which
        // Date reads as local, or end in "Z" for a fixed timezone, which Date
        // converts from UTC to local.
        const raw = t.due?.date || "";
        const when = raw.length > 10 ? new Date(raw) : null;
        return {
            id: t.id,
            content: plainText(t.content),
            date: when ? Qt.formatDate(when, "yyyy-MM-dd") : raw,
            time: when ? Qt.formatTime(when, "HH:mm") : "",
            recurring: !!t.due?.is_recurring,
            priority: t.priority || 1
        };
    }

    // Earliest date first. Within a day, timed tasks by time and ahead of
    // all-day ones, then Todoist's priority 4 (urgent) first.
    function byDueThenPriority(a, b) {
        if (a.date !== b.date)
            return a.date < b.date ? -1 : 1;
        if (a.time !== b.time) {
            if (a.time === "")
                return 1;
            if (b.time === "")
                return -1;
            return a.time < b.time ? -1 : 1;
        }
        return b.priority - a.priority;
    }
}
