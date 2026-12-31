# Security

## Reporting a vulnerability

Please report it privately, with GitHub's "Report a vulnerability" button in the Security tab of this repository. Don't open a public issue.

Say what you found, how to reproduce it and the versions of the app and macOS. I'll answer as soon as I can. This is a one-person project, so I can't promise a response time.

Only the latest release gets fixes.

## What the app does and does not do

- It does not implement any cryptography. Every connection is made by `/usr/bin/ssh`, the OpenSSH that comes with macOS.
- It opens no network connection of its own. It does not check for updates and sends no data anywhere.
- Host keys are checked against your `known_hosts`. A new key is shown before anything is sent, and a changed key ends the connection.
- Passwords are kept only in the macOS keychain, and only if you ask for it. A saved password is tied to the key of its server.
- A `ProxyCommand` in your `~/.ssh/config` only runs after the app has shown you the whole command and you have allowed it. The app asks again if the command changes. It remembers the command, not the contents of the program it runs. That program never gets a password from the app.
- Everything a server sends is treated as untrusted: file names, sizes, listings and messages.
- When it synchronizes two folders, the app only touches what was in the list you accepted, and looks at each file again just before: one that has changed is left alone. SFTP cannot check and change a file in one step, so a change made in that instant can be missed.
- The app is not sandboxed, because it has to run `ssh` and read `~/.ssh`. It runs with Hardened Runtime.
- Before it trusts its helper program, the app checks that its own bundle on disk is still what its signature sealed. This does not protect a saved password from another program in your account that can replace the whole app and have you open it again: macOS would then ask before giving it the keychain item, and that question is the only barrier.
- The releases are signed locally, not with an Apple Developer ID, and are not notarized. Check the SHA-256 of what you download against the one in the release.
