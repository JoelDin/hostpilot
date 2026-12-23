# Security policy

hostpilot runs commands on your servers over SSH. `hostpilot-mcp` lets an AI assistant ask it
to. Security reports are welcome and are handled before other work.

## Reporting a vulnerability

Please **do not open a public issue** for a vulnerability.

- Use GitHub's private reporting: **Security → Report a vulnerability** on
  <https://github.com/JoelDin/hostpilot/security/advisories/new>.
- If that is not possible, open an issue that only asks for a private contact, with no
  details.

Please include:

- the version (`hostpilot version`, `hostpilot-mcp --version`)
- the OS of the admin machine and of the hosts involved
- how to reproduce it: a minimal config, the tool call or command, and what happened

You will get an answer within a week. Fixes are released as a patch version and credited in
the changelog, unless you prefer otherwise.

## Supported versions

| Version | Supported |
|---|---|
| 1.2.x (latest) | yes |
| < 1.2 | no: upgrade to the latest release |

The MCP server and the CLI are released together with the same version number.

## Threat model (short)

The full description is in [docs/mcp.md, Safety model](docs/mcp.md#safety-model).

**Trusted**

- The **operator**: whoever writes `hostpilot.conf` and `hosts.conf` and starts the server with
  its flags.
- The admin machine, and the SSH keys and secrets on it.

**Untrusted**

- **The managed hosts' output.** A compromised host may print anything: escape sequences,
  invisible Unicode, prompt-injection text, malformed or forged JSON. It must not be able to:
  - crash the server;
  - forge another host's result;
  - break `--targets` isolation;
  - make its text look like instructions to the model.
- **The AI model and its tool calls.** A model can be wrong or manipulated, so the server
  enforces the policy itself:
  - write tools exist only with `--allow-write`;
  - host allowlists;
  - every change is a plan, then a single-use token bound to the exact arguments and hosts,
    then an optional user dialog;
  - argument validation;
  - rate limits.
  - A model can only do what the operator allowed.
- **Network clients of the HTTP transport.** They need the bearer token, which is mandatory
  off loopback. Host/Origin checks are on for loopback binds and with `--allowed-hosts`.

**Out of scope**

- Anything that already requires the operator's privileges on the admin machine, such as
  editing the config or replacing the scripts.
- Actions the operator explicitly allowed and the user approved.
- Data sent to the model provider: tool results go to whatever model the assistant uses. Use
  `--targets` to keep hosts out of reach.

Examples of what is in scope:

- a way to run a write without a valid token;
- a restore that escapes its staging directory;
- injection into the remote command line;
- a token that confirms different arguments or hosts than the ones planned;
- host output that changes another host's result or kills the server;
- a secret (SSH key, password, bearer token) that reaches the model, the logs or the child
  processes.
