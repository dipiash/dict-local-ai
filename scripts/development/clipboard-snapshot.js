ObjC.import('AppKit');
ObjC.import('Foundation');

function writeText(path, text) {
  const ok = $.NSString.alloc.initWithUTF8String(text).writeToFileAtomicallyEncodingError(path, true, $.NSUTF8StringEncoding, null);
  if (!ok) throw new Error(`cannot write ${path}`);
}

function save(dir) {
  const items = $.NSPasteboard.generalPasteboard.pasteboardItems;
  const count = items.isNil() ? 0 : items.count;
  const manifest = [];
  for (let i = 0; i < count; i++) {
    const item = items.objectAtIndex(i);
    const types = item.types;
    const entry = [];
    for (let j = 0; j < types.count; j++) {
      const type = types.objectAtIndex(j).js;
      const data = item.dataForType(type);
      if (data.isNil()) throw new Error(`clipboard type ${type} has no data`);
      const file = `${i}-${j}.bin`;
      if (!data.writeToFileAtomically(`${dir}/${file}`, true)) throw new Error(`cannot write ${file}`);
      entry.push({ type, file });
    }
    manifest.push(entry);
  }
  writeText(`${dir}/manifest.json`, JSON.stringify(manifest));
  return `saved ${count} items`;
}

function restore(dir) {
  const text = $.NSString.stringWithContentsOfFileEncodingError(`${dir}/manifest.json`, $.NSUTF8StringEncoding, null);
  if (text.isNil()) throw new Error('no manifest.json');
  const objects = $.NSMutableArray.array;
  for (const entry of JSON.parse(text.js)) {
    const item = $.NSPasteboardItem.alloc.init;
    for (const { type, file } of entry) {
      const data = $.NSData.dataWithContentsOfFile(`${dir}/${file}`);
      if (data.isNil() || !item.setDataForType(data, type)) throw new Error(`cannot restore type ${type}`);
    }
    objects.addObject(item);
  }
  const pasteboard = $.NSPasteboard.generalPasteboard;
  pasteboard.clearContents;
  if (objects.count > 0 && !pasteboard.writeObjects(objects)) throw new Error('cannot write the clipboard');
  return `restored ${objects.count} items`;
}

function run(argv) {
  const [mode, dir] = argv;
  if (!dir) throw new Error('usage: save|restore <folder>');
  if (mode === 'save') return save(dir);
  if (mode === 'restore') return restore(dir);
  throw new Error(`unknown mode ${mode}`);
}
