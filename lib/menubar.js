// Menu bar host. Run with: osascript -l JavaScript menubar.js STATE_DIR SCRIPT
//
// It runs its own event loop instead of NSApplication.run(). That avoids
// ObjC.registerSubclass and block callbacks, which are reported to hang or
// crash in osascript on some recent macOS versions.
ObjC.import('Cocoa');
ObjC.import('WebKit');
ObjC.import('stdlib');

function run(argv) {
  const state = argv[0], script = argv[1];
  const READ = $.NSUTF8StringEncoding;
  const read = (name) => {
    const s = $.NSString.stringWithContentsOfFileEncodingError(`${state}/${name}`, READ, null);
    return s.isNil() ? '' : s.js;
  };
  const app = $.NSApplication.sharedApplication;
  app.setActivationPolicy($.NSApplicationActivationPolicyAccessory);
  app.finishLaunching;

  const item = $.NSStatusBar.systemStatusBar.statusItemWithLength(-1); // variable width
  const button = item.button;
  button.toolTip = 'agwatch';
  button.setButtonType(1); // push on/off: `state` flips when AppKit presses it itself
  // Drawn by collect.pl; the system symbol is only a stand-in until it exists.
  const showIcon = () => {
    let icon = $.NSImage.alloc.initWithContentsOfFile(`${state}/icon.png`);
    if (icon.isNil()) icon = $.NSImage.imageWithSystemSymbolNameAccessibilityDescription('gauge', 'agwatch');
    if (icon.isNil()) return false;
    icon.size = $.NSMakeSize(18, 18);
    icon.setTemplate(true); // follows the light or dark menu bar
    button.image = icon;
    return true;
  };
  let limits = '', details = '';
  const showLabel = () => {
    const hasIcon = showIcon();
    const text = read('menubar').trim() === 'icon' ? '' : limits;
    button.title = text ? ' ' + text : hasIcon ? '' : 'AI';
    button.imagePosition = !hasIcon ? 0 : text ? 2 : 1; // none, left, image only
    button.toolTip = details || 'agwatch';
  };
  showLabel();

  const frame = $.NSMakeRect(0, 0, 420, 720);
  const webConfig = $.WKWebViewConfiguration.alloc.init;
  // In memory only: no WebKit data is left on disk. The theme is kept in STATE_DIR.
  webConfig.websiteDataStore = $.WKWebsiteDataStore.nonPersistentDataStore;
  const web = $.WKWebView.alloc.initWithFrameConfiguration(frame, webConfig);
  const controller = $.NSViewController.alloc.init;
  controller.view = web;
  const popover = $.NSPopover.alloc.init;
  popover.contentViewController = controller;
  popover.contentSize = $.NSMakeSize(420, 720);
  popover.behavior = 1; // transient: closes on an outside click
  popover.animates = false;

  const page = $.NSURL.fileURLWithPath(`${state}/panel.html`);
  const folder = $.NSURL.fileURLWithPathIsDirectory(state, true);
  let loaded = false, stale = false;
  const load = () => {
    loaded = true;
    stale = false;
    web.loadFileURLAllowingReadAccessToURL(page, folder);
  };

  let task = null, nextRun = 0, shownStamp = '', lastCommand = '';
  const INTERVALS = [0, 300, 900, 1800, 3600];
  const interval = () => {
    const v = parseInt(read('interval'), 10);
    return INTERVALS.includes(v) ? v : 300; // 0: only by hand
  };
  const schedule = () => { nextRun = interval() ? Date.now() + interval() * 1000 : Infinity; };
  const start = (args) => {
    if (task && task.isRunning) return false;
    task = $.NSTask.alloc.init;
    task.launchPath = '/bin/bash';
    task.arguments = $([script, 'collect'].concat(args));
    task.launch;
    return true;
  };
  const collect = () => { if (start([])) schedule(); };
  // Writes the page again with the changed setting. Asks no provider.
  const render = () => { start(['--keep']); };
  const showNew = () => {
    const [stamp, title, next, , ...more] = read('title.txt').split('\n');
    if (!stamp || stamp === shownStamp) return;
    shownStamp = stamp;
    if (interval() && Number(next)) nextRun = Number(next) * 1000; // also after a restart
    else schedule();
    limits = title;
    details = more.join('\n').trim();
    showLabel();
    // Nobody sees the page while it is closed, so do not render it every time.
    if (popover.isShown || !loaded) load();
    else stale = true;
  };
  // wasOpen is read before the click: the click itself may already close the popover.
  const toggle = (wasOpen) => {
    if (wasOpen) { popover.performClose(null); return; }
    if (stale) load();
    app.activateIgnoringOtherApps(true);
    popover.showRelativeToRectOfViewPreferredEdge(button.bounds, button, $.NSMinYEdge);
  };
  const pageCommand = () => {
    const t = web.title;
    const m = /^cmd:\d+:(refresh|quit|interval (\d+)|theme (auto|dark|light)|menubar (text|icon))$/.exec(t.isNil() ? '' : t.js);
    if (!m) { lastCommand = ''; return true; }
    if (m[0] === lastCommand) return true;
    lastCommand = m[0];
    if (m[1] === 'quit') return false;
    if (m[1] === 'refresh') collect();
    if (m[4]) {
      $(m[4]).writeToFileAtomicallyEncodingError(`${state}/menubar`, true, READ, null);
      showLabel();
    }
    if (m[3]) $(m[3]).writeToFileAtomicallyEncodingError(`${state}/theme`, true, READ, null);
    if (m[2] !== undefined && INTERVALS.includes(+m[2])) {
      $(m[2]).writeToFileAtomicallyEncodingError(`${state}/interval`, true, READ, null);
      schedule();
    }
    if (m[1] !== 'refresh') render();
    return true;
  };

  const ANY_EVENT = 0x1FFFFFFFFFFFFF;
  const started = Date.now();
  showNew();
  for (;;) {
    const open = popover.isShown;
    // Asleep until there is something to do. Clicks wake it up at once.
    const busy = task && task.isRunning;
    const idle = Math.max(1, Math.min(60, (nextRun - Date.now()) / 1000));
    const until = $.NSDate.dateWithTimeIntervalSinceNow(open ? 0.3 : busy ? 1 : idle);
    const event = app.nextEventMatchingMaskUntilDateInModeDequeue(ANY_EVENT, until, $.NSDefaultRunLoopMode, true);
    if (!event.isNil()) {
      // Number(): the bridge can return 64-bit integers as strings.
      const type = Number(event.type); // 1 = left mouse down, 3 = right mouse down
      if ((type === 1 || type === 3) && Number(event.windowNumber) === Number(button.window.windowNumber)) toggle(open);
      else app.sendEvent(event);
    }
    // A press that did not arrive as a mouse event (VoiceOver, for example).
    if (Number(button.state) !== 0) { button.state = 0; toggle(open); }
    if (!pageCommand()) break;
    if (Date.now() >= nextRun) collect();
    showNew();
    // Memory hygiene for a process that lives for weeks: exit once a day with
    // an error status, and launchd starts a fresh one.
    if (!open && Date.now() - started > 86400000) $.exit(75);
  }
  $.NSStatusBar.systemStatusBar.removeStatusItem(item);
  $.exit(0);
}
