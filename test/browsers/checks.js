const [other, done] = arguments;
const result = {errors: []};

async function check(target, name, action) {
  let timer;
  try {
    const deadline = new Promise((_, reject) => {
      timer = setTimeout(() => reject(Error("timeout")), 4000);
    });
    target[name] = await Promise.race([action(), deadline]);
  } catch (error) {
    result.errors.push(name + ": " + error);
  } finally {
    clearTimeout(timer);
  }
}

async function run() {
  for (const app of ["native", "rack"]) {
    const data = result[app] = {};
    const json = async (path, options) => {
      const response = await fetch("/" + app + path, options);
      if (!response.ok) throw Error(app + path + " returned " + response.status);
      return response.json();
    };
    await check(data, "url", () => json("/café?x=a%26b#omitted"));
    await check(data, "form", () => json("/form", {
      method: "POST", body: new URLSearchParams({title: "café au lait", value: "a&b"})
    }));
    await check(data, "upload", () => {
      const body = new FormData();
      body.append("title", "résumé");
      body.append("upload", new File([new Uint8Array([0, 1, 255])], "sample.bin"));
      return json("/upload", {method: "POST", body});
    });
    for (const path of ["redirect", "seeOther"]) {
      await check(data, path, () => json("/" + path, {method: "POST", body: "kept"}));
    }
    await check(data, "cookie", async () => {
      await json("/set");
      return [await json("/cookie"), document.cookie.includes(app + "=yes")];
    });
    await check(data, "socket", () => new Promise((resolve, reject) => {
      const url = new URL("/" + app + "/socket", location.href);
      url.protocol = location.protocol === "https:" ? "wss:" : "ws:";
      const socket = new WebSocket(url, "tana");
      let echo;
      socket.onopen = () => socket.send("é".repeat(128));
      socket.onmessage = event => { echo = event.data; socket.close(1000); };
      socket.onerror = () => reject(Error(app + " WebSocket error"));
      socket.onclose = event => resolve([socket.protocol, echo, event.code, socket.extensions]);
    }));
  }
  await check(result, "range", async () => {
    const response = await fetch("/asset", {headers: {Range: "bytes=2-4"}});
    return [response.status, response.headers.get("content-range"), await response.text(),
            response.headers.get("x-content-type-options")];
  });
  await check(result, "conditional", async () => {
    const first = await fetch("/asset", {cache: "no-store"});
    await first.text();
    const response = await fetch("/asset", {
      cache: "no-store", headers: {"If-None-Match": first.headers.get("etag")}
    });
    return [response.status, await response.text()];
  });
  await check(result, "download", async () => {
    const response = await fetch("/download");
    await response.text();
    return response.headers.get("content-disposition");
  });
  await check(result, "event", () => new Promise((resolve, reject) => {
    const events = new EventSource("/events");
    events.onmessage = event => { events.close(); resolve([event.data, event.lastEventId]); };
    events.onerror = () => { events.close(); reject(Error("EventSource error")); };
  }));
  await check(result, "cors", async () => {
    const allowed = await fetch(other + "/allowed", {headers: {"X-Tana": "1"}});
    const blocked = await fetch(other + "/blocked").then(() => "readable", () => "blocked");
    return [await allowed.text(), blocked];
  });
  await check(result, "stream", async () => {
    const reader = (await fetch("/stream")).body.getReader();
    const first = await reader.read();
    if (first.done) throw Error("missing stream data");
    await reader.cancel();
    return [first.value[0], (await reader.read()).done];
  });
  await check(result, "submission", () => new Promise((resolve, reject) => {
    const frame = document.createElement("iframe");
    frame.name = "submission";
    frame.hidden = true;
    frame.onload = () => {
      const page = frame.contentDocument;
      if (page.URL === "about:blank") return;
      const output = page.querySelector("output");
      if (output) resolve(JSON.parse(output.textContent));
      else reject(Error("missing form result"));
    };
    document.body.append(frame);
    const form = document.createElement("form");
    form.method = "post";
    form.action = "/submission";
    form.target = frame.name;
    form.innerHTML = '<input name="title" value="café &amp; tea"><textarea name="lines">one\ntwo</textarea>';
    document.body.append(form);
    form.requestSubmit();
  }));
  await check(result, "nosniff", () => new Promise(resolve => {
    const script = document.createElement("script");
    script.src = "/asset";
    script.onload = () => resolve("loaded");
    script.onerror = () => resolve("blocked");
    document.head.append(script);
  }));
  for (let i = 0; i < 5; ++i) await (await fetch("/reuse/" + i)).text();
  done(result);
}
run().catch(error => done({errors: [String(error)]}));
