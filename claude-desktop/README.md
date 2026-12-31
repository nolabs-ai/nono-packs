# Claude Desktop for macOS

Use [nono proxy](https://nono.sh/docs/cli/features/networking#standalone-proxy-nono-proxy)
to filter Claude Desktop's proxied web traffic while keeping Chromium's sandbox enabled.
This pack targets Desktop chat. For the terminal client, see [Claude Code](https://github.com/nolabs-ai/nono-packs/tree/main/claude).

**Only requests sent through the proxy are filtered.** Desktop and its helpers
can make direct connections. The pack cannot restrict files, protect or erase
`Cache_Data`, or stop all telemetry. Use a separate outbound firewall if you
need to enforce these limits across the app.

## Start a session

1. Install Claude Desktop and nono 0.84.0 or later. Use your normal macOS
   login session and home directory. Quit Desktop completely with Command-Q.
   A second launch can reuse a running process with different proxy settings.
2. Pull the pack and start the proxy in a terminal. Leave it running.

   ```bash
   nono pull nolabs-ai/claude-desktop
   nono proxy -v --profile nolabs-ai/claude-desktop --listen 127.0.0.1 --port 17891
   ```

   To test from the root of this repository before publication, skip the pull
   and use `--profile ./claude-desktop/policy.json` in every nono command.

3. Confirm nono is listening on that address before launching Desktop from
   another terminal. If the port is busy, pick a free port in both commands.

   ```bash
   /Applications/Claude.app/Contents/MacOS/Claude --proxy-server=http://127.0.0.1:17891
   ```

4. If Desktop prompts for **proxy** credentials, use `nono` and the session
   token printed by nono. Keep the token private. [Electron's proxy switch](https://www.electronjs.org/docs/latest/api/command-line-switches#--proxy-serveraddressport)
   cannot pass credentials in the proxy URL. A 407 response means the client
   has not authenticated. Some builds may never show a prompt.
5. Look for allowed CONNECT requests to `claude.ai` in the proxy terminal.
   A blank window, repeated 407 responses or no traffic means you haven't
   verified that Desktop can use the proxy. Quit Desktop before stopping
   the proxy with Ctrl-C.

## Check the policy

These checks run locally without sending a request or including a chat URL.

```bash
nono why --profile nolabs-ai/claude-desktop --host claude.ai
nono why --profile nolabs-ai/claude-desktop --host s-cdn.anthropic.com
```

Expect an allow through the proxy for `claude.ai` and an explicit denial for
`s-cdn.anthropic.com`. These checks describe policy. They cannot establish
which connections Desktop routes through the proxy.

The [profile](https://github.com/nolabs-ai/nono-packs/blob/main/claude-desktop/policy.json) allows a subset of [Anthropic's Desktop hosts](https://code.claude.com/docs/en/desktop#network-access-requirements)
for chat, static assets and sign-in challenges. It explicitly denies the Sift
script and beacon host and the Hexagon CDN and analytics domains, including
subdomains. Other destinations are denied by default. Sign-in checks, updates,
artifacts, connectors, and other features may need additional hosts.

HTTPS uses CONNECT tunnels. The proxy checks the hostname without decrypting
messages or installing a CA. Requests to allowed hosts can still contain
telemetry. No Claude Code hooks, plugins, project permissions or settings
changes are installed.

## Why a standalone proxy?

During macOS testing, Chromium's GPU and network helpers failed to initialize
their sandbox under `nono run` even with a local Mach registration rule.
The standalone proxy keeps Chromium's process isolation intact and requires
no raw Seatbelt rules.
