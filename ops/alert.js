const https = require("https");
const { URL } = require("url");

async function sendAlert(message) {
  const hook = process.env.ALERT_WEBHOOK_URL;
  if (!hook) return;
  const url = new URL(hook);
  const body = JSON.stringify({ text: message });
  await new Promise((resolve) => {
    const req = https.request({ method: "POST", hostname: url.hostname, path: url.pathname + url.search, headers: { "content-type": "application/json", "content-length": Buffer.byteLength(body) } }, (res) => { res.resume(); res.on("end", resolve); });
    req.on("error", () => resolve());
    req.write(body); req.end();
  });
}
module.exports = { sendAlert };
