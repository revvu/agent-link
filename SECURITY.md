# Security

## Reporting a problem

Report it privately: on this repository's **Security** tab, choose **Report a vulnerability**. Please do not open a
public issue for it. Say which version you run (`agent-link --version`), what you did and what happened, and leave out
keys, tokens and sign-in codes.

Fixes go into the newest version only.

## Who can use agent-link on your Mac

Any program running as your user can. The socket is mode 0600 in a 0700 folder and agentlinkd turns away every other
user, but it does not ask which program is calling. So a program you run can:

- send prompts through your accounts, and so spend your Claude or ChatGPT plan or an API key's money;
- have the agent start the MCP servers it names, which are programs that run as you;
- add and remove accounts;
- edit agent-link's files, the [switching](README.md#switching-between-accounts) setting included. No protocol call
  changes that setting, which guards against accidents, not against a hostile program.

A program running as you could already start `claude` or `codex` itself. agent-link does not protect you from one.

## What agent-link holds

- **Claude and Codex sign-ins** stay with Claude Code and Codex. agent-link never reads a token. An extra account's
  sign-in lives where Claude Code or Codex keeps it for that account's private folder.
- **API keys** are in the login Keychain, never in a file. They are sent only to their own server, over `https`, or
  over plain `http` to this Mac alone.
- **Prompts and replies** are not saved by agent-link, and it runs Claude Code and Codex so that they save no session.
  They do go to the provider that answers them.

[What is stored where](README.md#what-is-stored-where) lists the files.

## In scope

A way for another user of the Mac, a web page or a machine on the network to reach the socket; a key, prompt or
sign-in that goes anywhere but its own provider; an agent that gets tools the app did not name; and a sign-in or
folder that `remove` says is gone and is not.

Problems in Claude Code or Codex themselves go to Anthropic or OpenAI.
