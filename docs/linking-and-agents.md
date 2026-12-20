# Linked computers and the agent bridge

This describes two features of Claudeman for Mac. Claudeman for Windows needs the same features, built to the same contract, so that a Mac and a Windows PC can use each other's projects and their Claude sessions can work together.

1. **Linked computers.** One Claudeman pairs with another Claudeman, the same way the iPhone app does. Then it shows the other computer's projects and sessions, and lets you chat with those sessions.
2. **Agent bridge.** Each Claudeman runs a small MCP server on `127.0.0.1` and gives it to every Claude Code session it starts. Through it, Claude can list the sessions on this computer and on linked computers, start one, send it a message and wait for the reply. Nothing goes through a cloud service. Traffic goes straight between the two Claudeman apps over the existing remote API.

Each direction is separate. For the Mac to drive the PC, the Mac links to the PC. For the PC to drive the Mac, the PC links to the Mac. Most people will do both.

## What each app must already serve

The remote API is in `Packages/ClaudemanKit` (`RemoteAPI.swift`, `ChatAPI.swift`, `Prompt.swift`, `FolderAPI.swift`). The Windows app must serve all of it with the same JSON:

| Method and path | Purpose |
| --- | --- |
| `GET /api/info` | `ServerInfo`, no token. Include a stable `id`. Clients use it to refuse linking to themselves and to check a new address before they send a token there. |
| `POST /api/pair` | `PairRequest` to `PairResponse`. The 6-digit code comes from Settings › Remote › Pair Device. |
| `GET /api/status` | `StatusResponse`, including `folders` and each project's `folderID`. |
| `POST /api/projects/{id}/sessions` | Start a session: `LaunchRequest` with `new` or `continueLast`. |
| `POST /api/sessions/{id}/restart`, `/stop`, `DELETE /api/sessions/{id}` | Restart, stop, or close a session. |
| `GET /api/sessions/{id}/chat?after=N` | `ChatResponse`: transcript messages after a cursor, the screen, any pending prompt, and activity. |
| `POST /api/sessions/{id}/input` | `InputRequest`: text (pasted), then keys, then Enter if `submit` is set. |
| `POST /api/sessions/{id}/answer` | `AnswerRequest` for the current `PendingPrompt`. |
| `POST /api/folders`, `PATCH`/`DELETE /api/folders/{id}`, `PUT /api/projects/{id}/folder` | Folders. |

Two details matter for the agent bridge:

- `ChatResponse.activity.isWorking` must be true while Claude is working. On the Mac this comes from "esc to interrupt" on the screen. The bridge decides a reply is finished when this has been false for two polls in a row.
- `ChatResponse.prompt` must be set while Claude Code waits on a question or permission prompt, such as the "Trust this folder?" prompt in a new folder. The bridge stops waiting and returns the prompt.

## Linked computers (client side)

- **Add a computer:** browse Bonjour `_claudeman._tcp`, and leave out this computer and those already linked. Or type a host and port. Then type the 6-digit code.
- **Before pairing:**
  - Call `GET /api/info`.
  - Refuse if `apiVersion` differs.
  - Refuse if `id` equals this computer's own id.
  - Refuse if a computer with that `id` is already linked.
- **Pair:** `POST /api/pair` with this computer's name as `deviceName`. Store `token`, `server.id`, `server.addresses` and `server.port`.
- **Storing tokens:** the Mac keeps them in `linked-computers.json`, in its data folder, readable by the user only. On Windows, use DPAPI (`ProtectedData`) or the Credential Manager.
- **Polling:** poll `GET /api/status` every 4 seconds.
- **When requests fail:**
  - Try every address the computer has reported, plus Bonjour by name.
  - Before you send the token to an address, check that `GET /api/info` there returns the same `id`. Switch to the first address that works.
  - On `401`, tell the user this computer was removed on the other side.
- **UI:**
  - Show one sidebar section per linked computer, with its projects (and their folder).
  - Selecting a project shows its sessions as tabs, plus a chat view: messages, a prompt card with buttons, a key bar (Esc, ↑, ↓, Enter, Shift+Tab, Ctrl+C), a terminal screen toggle and a message box.
  - Ended sessions offer Continue and New.

## Agent bridge (MCP server)

### Transport

- **Server:**
  - Streamable HTTP MCP on `127.0.0.1`, on a free port picked at launch. Never on other interfaces.
  - Each request is one JSON-RPC message (or a batch) in a `POST /mcp`. Reply with `application/json`. Answer notifications with `202` and no body. Answer `GET` with `405`; there is no server-sent stream.
- **Auth:** `Authorization: Bearer <secret>`. Make a new random secret at every launch.
- **Connection lifetime:** keep connections open for at least 32 minutes, because `send_message` can wait up to 30 minutes.
- **Methods:** `initialize` (echo a supported `protocolVersion`, `capabilities.tools`, `serverInfo`, `instructions`), `ping`, `tools/list`, `tools/call`. Return tool failures as results with `isError: true`, not as JSON-RPC errors.

### Giving it to sessions

- **Each session:**
  - When Claudeman starts `claude`, add `--mcp-config <file>`.
  - Write the file just before launch, readable by the user only (an ACL on Windows). Delete it when the session ends.
  - Keep the secret out of the command line, where other users could see it in the process list.

  ```json
  {
    "mcpServers": {
      "claudeman": {
        "type": "http",
        "url": "http://127.0.0.1:<port>/mcp",
        "headers": {
          "Authorization": "Bearer <secret>",
          "X-Claudeman-Session": "<Claudeman session id>"
        }
      }
    }
  }
  ```

  `X-Claudeman-Session` tells the bridge which session is calling, so its messages can say who sent them.
- **Shared config:** also write the same file without that header to `<data folder>/agent/claudeman.json`. Then a `claude` started outside Claudeman can use the tools too.
- **Clean-up and setting:** clear the `agent` folder at launch. Add a setting, on by default: "Let Claude sessions talk to other sessions".

### Tools

`computer` is a linked computer's name or id. `"this"` (also `"local"`, `"here"`, this computer's own name, or its id) means this computer. Tool calls on this computer go through the same handler as the remote API, with the token check skipped.

| Tool | Arguments | Behaviour |
| --- | --- | --- |
| `list_sessions` | `computer?` | This computer and each linked one, with each project's name, id, path and folder. Each session shows its name, title, id and state: working, idle, ended, or waiting on a question. Unreachable computers say so. |
| `start_session` | `computer`, `project` (name, part of a name, or id), `mode?` `new`/`continue` | Returns the new session id. |
| `send_message` | `computer`, `session`, `text`, `wait?` (true), `timeout_seconds?` (300, max 1800) | Read the chat first to get the cursor. Refuse if the session ended, or if a prompt is pending: return the prompt and point to `answer_prompt`. Type the header line below, a blank line and `text`, with `submit: true`. Then wait (see below). |
| `wait_for_reply` | `computer`, `session`, `timeout_seconds?` | Wait from the last cursor read for that session. |
| `read_messages` | `computer`, `session`, `count?` (20) | The last N messages. |
| `get_screen` | `computer`, `session` | Screen lines. |
| `answer_prompt` | `computer`, `session`, `option` (number shown, or label), `text?` | Matches the number, then the exact label, then part of the label. |
| `press_keys` | `computer`, `session`, `keys` (`TerminalKey` raw values) | |
| `stop_session` | `computer`, `session` | |

The header line on every message:

```
[Message from Claude Code on <this computer>, project <project> (<session name>, session id <id>), sent through Claudeman. Your reply is returned to it automatically.]
```

**Waiting:**

1. Poll `chat?after=<cursor>` every 2 seconds, and collect new messages.
2. Stop if a prompt is pending or the session has ended.
3. Stop when `isWorking` is false for 2 polls in a row, after an assistant message has arrived or after work was seen.
4. On timeout, return what arrived so far, plus "Still working… call wait_for_reply".

Return assistant text in full. Show each tool as `· Tool: detail`. Leave out user messages. Then add "(The session has ended.)" or the pending prompt, if either applies. Cut results to the last 40,000 characters.

## Tested on the Mac

Using a separate data folder, through the bridge:

- `initialize`, `tools/list` and `list_sessions` worked, and a wrong token was rejected with 401.
- `start_session` worked, and `send_message` returned the "Trust this folder?" prompt.
- `answer_prompt` with "Yes, I trust this folder" worked, and `send_message` with "Reply with just the word pong." returned `pong`.
- The started session used `mcp__claudeman__list_sessions` itself.
- Session 1 started Session 2 and asked it a question. Session 2 answered `51`, and it received the header line naming Session 1.

Not tested yet: linking two real computers, because that needs a pairing code typed on the other machine.
