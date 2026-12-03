// Requests of Node's fetch for the forms scenario of capture.rb.
//   node test/captures/tool/clients/forms.mjs http://127.0.0.1:47381
const base = process.argv[2];

async function run(label, url, init) {
  try {
    const response = await fetch(url, init);
    await response.text();
  } catch (error) {
    console.log(`${label}: ${error.message}`);
  }
}

const pairs = [["q", "café au lait"], ["tags[]", "a&b"], ["pct", "100%"]];
const file = new File(["file data\n"], 'résumé "final" \\ x.txt', { type: "text/plain" });
const form = new FormData();
form.append("title", "café");
form.append("upload", file);

await run("get", `${base}/node/get?q=café au lait&pct=100%&tags[]=a b`);
await run("get-params", `${base}/node/get-params?${new URLSearchParams(pairs)}`);
await run("urlencoded", `${base}/node/urlencoded`, { method: "POST", body: new URLSearchParams(pairs) });
await run("multipart", `${base}/node/multipart`, { method: "POST", body: form });
await run("string", `${base}/node/string`, { method: "POST", body: "hello" });
await run("json", `${base}/node/json`, { method: "POST", headers: { "content-type": "application/json" }, body: '{"a":1}' });
await run("cookie", `${base}/node/cookie`, { headers: { cookie: 'sid=31d4d96e; theme="dark"' } });
await run("range", `${base}/node/range`, { headers: { range: "bytes=0-99" } });
