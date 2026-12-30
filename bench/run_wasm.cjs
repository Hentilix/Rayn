'use strict';
const fs = require('node:fs');
const [, , file, count] = process.argv;
const runs = Number(count);
if (process.argv.length !== 4 || !/^[1-9]\d*$/.test(count) || !Number.isSafeInteger(runs)) {
    throw new Error('usage: node bench/run_wasm.cjs <file.wasm> <runs>');
}

const program = new WebAssembly.Module(fs.readFileSync(file));
const times = [];
let stdout;
for (let i = 0; i < runs; i++) {
    const chunks = [];
    const success = Symbol('proc_exit(0)');
    const instance = new WebAssembly.Instance(program, { wasi_snapshot_preview1: {
        fd_write(fd, iov, count, written) {
            if (fd !== 1 && fd !== 2) throw new Error('unexpected fd ' + fd);
            const memory = instance.exports.memory.buffer;
            const view = new DataView(memory);
            let total = 0;
            for (let j = 0; j < count; j++, iov += 8) {
                const ptr = view.getUint32(iov, true);
                const size = view.getUint32(iov + 4, true);
                const bytes = Buffer.from(new Uint8Array(memory, ptr, size));
                if (fd === 1) chunks.push(bytes);
                else process.stderr.write(bytes);
                total += size;
            }
            view.setUint32(written, total, true);
            return 0;
        },
        proc_exit(code) {
            if (code !== 0) throw new Error('proc_exit(' + code + ')');
            throw success;
        }
    } });
    const start = process.hrtime.bigint();
    try {
        instance.exports._start();
    } catch (err) {
        if (err !== success) throw err;
    }
    times.push(Number(process.hrtime.bigint() - start));
    const output = Buffer.concat(chunks);
    if (i && !output.equals(stdout)) throw new Error('inconsistent Wasm stdout');
    stdout = output;
}

const sorted = [...times].sort((a, b) => a - b);
const median = (sorted[Math.floor((runs - 1) / 2)] + sorted[Math.floor(runs / 2)]) / 2;
console.log(JSON.stringify({stdout: stdout.toString(), times_ns: times, median_ns: median}));
