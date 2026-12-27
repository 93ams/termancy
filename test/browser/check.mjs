// `termancy serve --web --tls-cert` in a real browser: the page loads over HTTPS with a
// certificate the browser trusts, shows what the program prints, passes on keys and the
// window's size, shows the exit status, and lets nobody in without the token.
//
//     node test/browser/check.mjs <termancy> <chrome>
//
// Needs Node 22 (its WebSocket), openssl, and certutil (libnss3-tools). HOME must be a scratch
// directory: a certificate authority is added to the browser's store in it.

import { execFileSync, spawn } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { createInterface } from "node:readline";

const [termancy, chrome] = process.argv.slice(2).map((path) => resolve(path));
if (existsSync(join(process.env.HOME, ".pki"))) throw new Error("HOME is not a scratch directory");
const dir = mkdtempSync(join(tmpdir(), "termancy-browser-"));
const children = [];
const quit = (status, message) => {
  console.log(message);
  for (const child of children) child.kill();
  setTimeout(() => {
    rmSync(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
    process.exit(status);
  }, 500);
};
setTimeout(() => quit(1, "FAIL: not done in 90 seconds"), 90_000).unref();

const openssl = (...args) => execFileSync("openssl", args, { cwd: dir, stdio: "pipe" });
openssl("req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes",
  "-keyout", "ca.key", "-out", "ca.pem", "-subj", "/CN=termancy test CA", "-days", "2");
openssl("req", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes",
  "-keyout", "key.pem", "-out", "leaf.csr", "-subj", "/CN=localhost");
writeFileSync(join(dir, "leaf.ext"), "subjectAltName=DNS:localhost\nextendedKeyUsage=serverAuth\n");
openssl("x509", "-req", "-in", "leaf.csr", "-CA", "ca.pem", "-CAkey", "ca.key", "-CAcreateserial",
  "-out", "cert.pem", "-days", "2", "-extfile", "leaf.ext");
const store = join(process.env.HOME, ".pki", "nssdb");
mkdirSync(store, { recursive: true });
execFileSync("certutil", ["-d", `sql:${store}`, "-N", "--empty-password"]);
execFileSync("certutil", ["-d", `sql:${store}`, "-A", "-t", "C,,", "-n", "termancy-test",
  "-i", join(dir, "ca.pem")]);

const lineOf = (child, pattern) => new Promise((done, failed) => {
  createInterface({ input: child.stderr }).on("line", (line) => {
    const match = line.match(pattern);
    if (match) done(match[1]);
  });
  child.on("exit", () => failed(new Error(`${child.spawnargs[0]} ended early`)));
});
const start = (command, args) => {
  const child = spawn(command, args, { stdio: ["ignore", "ignore", "pipe"] });
  children.push(child);
  return child;
};

const program = 'echo ready; read -r word; echo "got $word"; stty size; exit 3';
const link = (await lineOf(
  start(termancy, ["serve", "--web", "--tls-cert", join(dir, "cert.pem"),
    "--tls-key", join(dir, "key.pem"), "-l", "127.0.0.1:0", "--", "sh", "-c", program]),
  /(https:\/\/\S+)/,
)).replace("127.0.0.1", "localhost");
const debug = await lineOf(
  start(chrome, ["--headless=new", "--remote-debugging-port=0", `--user-data-dir=${dir}/profile`,
    "--no-first-run", "--disable-gpu", "--disable-dev-shm-usage", "--window-size=1000,700",
    ...(process.getuid() === 0 ? ["--no-sandbox"] : []), "about:blank"]),
  /DevTools listening on (ws:\S+)/,
);

const base = debug.replace(/^ws/, "http").replace(/\/devtools.*/, "");
const [page] = (await (await fetch(`${base}/json/list`)).json()).filter((t) => t.type === "page");
const socket = new WebSocket(page.webSocketDebuggerUrl);
await new Promise((done) => { socket.onopen = done; });
let last = 0;
const waiting = new Map();
const problems = [];
socket.onmessage = ({ data }) => {
  const message = JSON.parse(data);
  if (message.id) return waiting.get(message.id)(message);
  const { method, params } = message;
  if (method === "Runtime.exceptionThrown") problems.push(params.exceptionDetails.text);
  // The browser asks for an icon by itself; there is none.
  if (method === "Log.entryAdded" && params.entry.level === "error" &&
    !params.entry.url?.endsWith("/favicon.ico")) problems.push(params.entry.text);
};
const call = (method, params = {}) => new Promise((done, failed) => {
  waiting.set(++last, (m) => (m.error ? failed(new Error(`${method}: ${m.error.message}`)) : done(m.result)));
  socket.send(JSON.stringify({ id: last, method, params }));
});
const evaluate = async (expression) =>
  (await call("Runtime.evaluate", { expression, returnByValue: true })).result.value;
const shows = async (what, pattern) => {
  let text;
  for (let i = 0; i < 100; i++) {
    text = await evaluate("document.querySelector('.xterm-rows')?.innerText ?? document.body.innerText");
    if (pattern.test(text)) return console.log(`ok: ${what}`), text;
    await new Promise((done) => setTimeout(done, 100));
  }
  throw new Error(`${what}: the page shows ${JSON.stringify(text)}`);
};

try {
  await call("Runtime.enable");
  await call("Log.enable");
  await call("Page.enable");
  const { errorText } = await call("Page.navigate", { url: link });
  if (errorText) throw new Error(`the page does not load: ${errorText}`);
  await shows("the program's output", /ready/);
  if (await evaluate("location.protocol + isSecureContext") !== "https:true") throw new Error("not a secure page");
  if (await evaluate("location.search") !== "") throw new Error("the token stays in the address");
  await call("Emulation.setDeviceMetricsOverride",
    { width: 600, height: 400, deviceScaleFactor: 1, mobile: false });
  await new Promise((done) => setTimeout(done, 500));
  const rows = await evaluate("document.querySelectorAll('.xterm-rows > div').length");
  await call("Input.insertText", { text: "héllo" });
  for (const type of ["keyDown", "keyUp"])
    await call("Input.dispatchKeyEvent", { type, key: "Enter", code: "Enter", windowsVirtualKeyCode: 13, text: "\r" });
  await shows("what was typed", /got héllo/);
  await shows("the window's new size", new RegExp(`^${rows} \\d+`, "m"));
  await shows("the exit status", /exited with status 3/);
  await call("Network.enable");
  await call("Network.clearBrowserCookies");
  await call("Page.navigate", { url: new URL("/", link).href });
  await new Promise((done) => setTimeout(done, 500));
  if (await evaluate("document.querySelector('#terminal') !== null")) throw new Error("let in without a token");
  console.log("ok: nobody without the token");
  const unexpected = problems.filter((text) => !/status of 401/.test(text));
  if (unexpected.length) throw new Error(`the browser complains: ${unexpected.join("; ")}`);
  quit(0, "ok: no complaint from the browser");
} catch (error) {
  quit(1, `FAIL: ${error.message}`);
}
