ObjC.import('AppKit');
ObjC.import('ApplicationServices');
ObjC.import('CoreGraphics');
ObjC.import('Foundation');
ObjC.bindFunction('AXUIElementCopyAttributeValue', ['int', ['id', 'id', 'id *']]);

const DRY = $.NSProcessInfo.processInfo.environment.objectForKey('DICT_UI_EVENT_DRY_RUN').js === '1';
const CLICK_HOLD = 0;

function axValue(element, name) {
  const ref = Ref();
  if ($.AXUIElementCopyAttributeValue(element, $(name), ref) !== 0) return undefined;
  return ObjC.unwrap(ref[0]);
}

function front(pid) {
  return $.NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier === pid;
}

function targetAt(pid, x, y, role, descriptions) {
  if (!front(pid)) throw new Error('Test window is not active: nothing was sent');
  const ref = Ref();
  const err = $.AXUIElementCopyElementAtPosition($.AXUIElementCreateSystemWide(), x, y, ref);
  if (err !== 0) throw new Error('No element at the point (AX error ' + err + '): nothing was sent');
  const owner = Ref();
  $.AXUIElementGetPid(ref[0], owner);
  if (owner[0] !== pid) throw new Error('The point belongs to another process: nothing was sent');
  const element = ObjC.castRefToObject(ref[0]);
  const foundRole = axValue(element, 'AXRole');
  const description = axValue(element, 'AXDescription');
  if (foundRole !== role || descriptions.split('|').indexOf(description) < 0) {
    throw new Error('The point has ' + foundRole + ' "' + description + '", expected ' + role + ' "' + descriptions + '": nothing was sent');
  }
  return element;
}

function requireFocusRole(pid, role) {
  if (!front(pid)) throw new Error('Test window is not active: nothing was sent');
  if (!role) return;
  const focused = Ref();
  const code = $.AXUIElementCopyAttributeValue(ObjC.castRefToObject($.AXUIElementCreateApplication(pid)), $('AXFocusedUIElement'), focused);
  if (code !== 0) {
    throw new Error('No focused element (AX error ' + code + '), expected ' + role + ': nothing was sent');
  }
  const found = axValue(focused[0], 'AXRole');
  if (found !== role) throw new Error('Focus is ' + found + ', expected ' + role + ': nothing was sent');
}

function postKey(pid, code) {
  for (const down of [true, false]) {
    if (DRY) console.log('SENT key ' + code + (down ? ' down' : ' up'));
    else $.CGEventPostToPid(pid, $.CGEventCreateKeyboardEvent(null, code, down));
    if (down) delay(0.03);
  }
}

function postMouse(type, point, label) {
  if (DRY) console.log('SENT mouse ' + label);
  else $.CGEventPost($.kCGSessionEventTap, $.CGEventCreateMouseEvent(null, type, point, 0));
}

function clock() { return $.NSProcessInfo.processInfo.systemUptime; }

function run(argv) {
  const kind = argv[0];
  const pid = parseInt(argv[1], 10);
  if (kind === 'click') {
    const x = parseFloat(argv[2]);
    const y = parseFloat(argv[3]);
    const point = $.CGPointMake(x, y);
    targetAt(pid, x, y, argv[4], argv[5]);
    postMouse($.kCGEventLeftMouseDown, point, 'down');
    delay(CLICK_HOLD);
    try {
      targetAt(pid, x, y, argv[4], argv[5]);
    } finally {
      postMouse($.kCGEventLeftMouseUp, point, 'up');
    }
    return 'ok';
  }
  if (kind === 'key') {
    requireFocusRole(pid, argv[3]);
    postKey(pid, parseInt(argv[2], 10));
    return 'ok';
  }
  if (kind === 'arrow') {
    const x = parseFloat(argv[3]);
    const y = parseFloat(argv[4]);
    const slider = targetAt(pid, x, y, argv[5], argv[6]);
    const pause = argv[7] ? parseFloat(argv[7]) : 0;
    const before = axValue(slider, 'AXValue');
    const t0 = clock();
    postKey(pid, parseInt(argv[2], 10));
    delay(0.15 + pause);
    const after = axValue(targetAt(pid, x, y, argv[5], argv[6]), 'AXValue');
    const t1 = clock();
    if (!Number.isFinite(before) || !Number.isFinite(after)) {
      throw new Error('The slider value could not be read: ' + before + ' -> ' + after);
    }
    return before + ' ' + after + ' ' + (t1 - t0).toFixed(3);
  }
  throw new Error('Unknown event kind: ' + kind);
}
