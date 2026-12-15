// KWin script: Sway app-toggle semantics (user/wm/sway/scripts/app-toggle.sh) for Plasma 6.
// "use strict" and APPS ([{id, name, keys, match, title}]) are prepended by user/wm/plasma6/sway-keys.nix.
//   no window          -> launch (systemd user unit sway-app-toggle@<id>.service)
//   1 window, active   -> minimize (Sway: scratchpad)
//   2+, one active     -> activate the next one (creation order)
//   else               -> show + activate, a minimized one first (Sway: hidden first)
// Only normal non-transient windows count; an active dialog counts as its main window (else app + dialog would cycle
// instead of minimizing; KWin minimizes the transients with their main window).

var pending = {}; // id -> launch time; a second press while the app is starting is dropped (Sway: flock, 20 s)
var PENDING_MS = 20000;
var regexes = {};

function matches(w, a) {
    if (!w.normalWindow || w.transient) return false; // KWin 6.6.6 xdgshellwindow.cpp: a Wayland dialog is type Normal, told apart only by transient
    if (a.title) {
        var re = regexes[a.id] || (regexes[a.id] = new RegExp(a.match, "i"));
        return re.test(w.caption || "");
    }
    // resourceName is not compared: Zen is class zen-beta but name "zen" (measured on DESK_A 2026-11-30).
    return (w.resourceClass || "").toLowerCase() === a.match ||
        (w.desktopFileName || "").toLowerCase() === a.match;
}

function show(w) {
    if (w.minimized) {
        if (!w.onAllDesktops) w.desktops = [workspace.currentDesktop];
        var out = workspace.activeScreen;
        if (out && w.output !== out) workspace.sendClientToScreen(w, out);
        w.minimized = false;
    }
    workspace.activeWindow = w;
}

function launch(a) {
    var now = Date.now();
    if (pending[a.id] && now - pending[a.id] < PENDING_MS) return;
    pending[a.id] = now;
    callDBus("org.freedesktop.systemd1", "/org/freedesktop/systemd1", "org.freedesktop.systemd1.Manager",
        "StartUnit", "sway-app-toggle@" + a.id + ".service", "replace");
}

function toggle(a) {
    var all = workspace.windowList();
    var wins = [];
    for (var i = 0; i < all.length; i++) if (matches(all[i], a)) wins.push(all[i]);
    if (wins.length === 0) { launch(a); return; }
    delete pending[a.id];

    var active = workspace.activeWindow;
    for (var d = 0; active && active.transient && active.transientFor && d < 8; d++) active = active.transientFor;
    var idx = wins.indexOf(active);
    if (idx >= 0) {
        if (wins.length === 1) { if (active.minimizable) active.minimized = true; return; }
        show(wins[(idx + 1) % wins.length]);
        return;
    }
    for (var j = 0; j < wins.length; j++) if (wins[j].minimized) { show(wins[j]); return; }
    show(wins[0]);
}

workspace.windowAdded.connect(function (w) {
    for (var id in pending) {
        for (var k = 0; k < APPS.length; k++) {
            if (APPS[k].id === id && matches(w, APPS[k])) { delete pending[id]; break; }
        }
    }
});

APPS.forEach(function (a) {
    registerShortcut("SwayAppToggle " + a.id, "App toggle: " + a.name, a.keys, function () { toggle(a); });
});
