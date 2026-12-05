// Run the pure codecs from Bend's generated module without its native backend.
import { readFileSync, writeFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const [modulePath, format, input, output, codec = 'none'] = process.argv.slice(2);
if (!output || !['ipc', 'ipc-file', 'parquet'].includes(format)) {
  throw new Error('usage: node ipc_interop.mjs <compiled.mjs> <ipc|ipc-file|parquet> <input> <output> [codec]');
}
const { default: codecs } = await import(pathToFileURL(resolve(modulePath)));

function unwrap(result) {
  if (result.$ === 'Fail') throw new Error(result.error.snd);
  return result.value;
}

function toBytes(encoded) {
  const result = [];
  while (encoded.$ === 'Con') {
    result.push(encoded.head);
    encoded = encoded.tail;
  }
  return Buffer.from(result);
}

let bytes = { $: 'Nil' };
const data = readFileSync(input);
for (let i = data.length - 1; i >= 0; i--) {
  bytes = { $: 'Con', head: data[i], tail: bytes };
}
const table = unwrap(codecs.decode(format, bytes));
writeFileSync(output + '.arrows', toBytes(unwrap(codecs.encode_ipc(table))), { flag: 'wx' });
writeFileSync(output + '.arrow', toBytes(unwrap(codecs.encode_ipc_file(table))), { flag: 'wx' });
writeFileSync(output + '.parquet', toBytes(unwrap(codecs.encode_parquet(codec, table))), { flag: 'wx' });
