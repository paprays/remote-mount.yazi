# remote-mount.yazi

Mount remotes on demand when you `cd` into them, and unmount them after they sit idle.

- **SSH hosts** from `~/.ssh/config` → `<sftp_dir>/<host>` (rclone sftp)
- **WebDAV / rclone remotes** → `<webdav_dir>/<remote>`
- **KDE Connect devices** → `<kdeconnect_dir>/<device name>`, mounted through kdeconnectd and opened at `kdeconnect_path`

A background watchdog unmounts a remote once no process has its cwd or an open file inside it for `idle_timeout` seconds.

## Install

```sh
ya pkg add paprays/remote-mount
```

Requires `rclone` (sftp / WebDAV), and `kdeconnect-cli` + `qdbus6` for KDE Connect.

## Setup

```lua
-- init.lua
require("remote-mount"):setup({
	sftp_dir = "/mnt/sftp/hosts",
	webdav_dir = "/mnt/webdav",
	webdav_remotes = { "openlist" },
	connect_timeout = 5,
	idle_timeout = 600, -- seconds; 0 disables auto-unmount
	jump_remote_home = true,
	clean_stale = true,
	vfs_cache_mode = "full",
	kdeconnect_dir = "/mnt/sftp/kdeconnect",
	kdeconnect_path = "storage/emulated/0",
})
```

All directories must be writable by you.

## Commands

```toml
# keymap.toml
{ on = ["M", "s"], run = "plugin remote-mount -- sync", desc = "Refresh remote stubs" },
{ on = ["M", "x"], run = "plugin remote-mount -- unmount-all", desc = "Unmount all remotes" },
```

## KDE Connect notes

KDE Connect opens SFTP on a random port with a one-time password, so it is mounted through its D-Bus API instead of rclone. The phone must be reachable and have the *Filesystem expose* plugin enabled.
