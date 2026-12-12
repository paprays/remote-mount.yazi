-- remote-mount.yazi
-- Automatically mounts:
-- 1. SSH hosts from ~/.ssh/config under <sftp_dir>/<host>
-- 2. WebDAV remotes under <webdav_dir>/<remote>
-- Automatically unmounts via background watchdog when idle for <idle_timeout> seconds (default: 600s / 10min).

local M = {}

local HOME = os.getenv("HOME") or ""

local DEFAULT_CONFIG = {
	sftp_dir = "/mnt/sftp/hosts",
	webdav_dir = "/mnt/webdav",
	webdav_remotes = { "openlist" },
	ssh_config = HOME .. "/.ssh/config",
	connect_timeout = 5,
	idle_timeout = 600, -- 10 minutes in seconds (0 to disable idle unmount)
	jump_remote_home = true,
	clean_stale = true,
	vfs_cache_mode = "full",
	-- KDE Connect: one stub dir per paired device; cd into it mounts via kdeconnectd (sshfs)
	kdeconnect_dir = "/mnt/sftp/kdeconnect",
	kdeconnect_path = "storage/emulated/0",
}

local set_state = ya.sync(function(st, key, value)
	st[key] = value
end)

local get_state = ya.sync(function(st, key)
	return st[key]
end)

local function get_config()
	return get_state("config") or DEFAULT_CONFIG
end

local function escape_pattern(str)
	return str:gsub("([%^%$%(%)%%%[%]%*%+%-%?])", "%%%1")
end

local get_cwd = ya.sync(function()
	if cx.active and cx.active.current and cx.active.current.cwd then
		return tostring(cx.active.current.cwd.path or cx.active.current.cwd)
	end
	return ""
end)

local function is_mounted(path)
	local status, _ = Command("mountpoint"):arg("-q"):arg(path):status()
	return status ~= nil and status.success == true
end

local function get_mounted_paths(cfg)
	local mounted = {}
	local out, _ = Command("findmnt"):arg("-nlo"):arg("TARGET"):output()
	if out and out.stdout then
		local esc_sftp = escape_pattern(cfg.sftp_dir)
		local esc_webdav = escape_pattern(cfg.webdav_dir)
		for line in out.stdout:gmatch("[^\r\n]+") do
			if line:match("^" .. esc_sftp .. "/[^/]+$") or line:match("^" .. esc_webdav .. "/[^/]+$") then
				mounted[line] = true
			end
		end
	end
	return mounted
end

local function parse_ssh_file(filepath, seen, hosts)
	local f = io.open(filepath, "r")
	if not f then
		return
	end

	for line in f:lines() do
		local clean = line:gsub("#.*$", ""):gsub("^%s+", ""):gsub("%s+$", "")
		if clean ~= "" then
			local inc = clean:match("^[Ii][Nn][Cc][Ll][Uu][Dd][Ee]%s+(.+)$")
			if inc then
				for raw_path in inc:gmatch("%S+") do
					local inc_path = raw_path:gsub('^["\']', ''):gsub('["\']$', '')
					if inc_path:sub(1, 2) == "~/" then
						inc_path = HOME .. inc_path:sub(2)
					elseif inc_path:sub(1, 1) ~= "/" then
						inc_path = HOME .. "/.ssh/" .. inc_path
					end
					parse_ssh_file(inc_path, seen, hosts)
				end
			else
				local host_part = clean:match("^[Hh][Oo][Ss][Tt]%s+(.+)$")
				if host_part then
					for raw_name in host_part:gmatch("%S+") do
						local name = raw_name:gsub('^["\']', ''):gsub('["\']$', '')
						if name ~= "" and not name:match("[*?!]") and not seen[name] then
							seen[name] = true
							table.insert(hosts, name)
						end
					end
				end
			end
		end
	end
	f:close()
end

local function get_ssh_hosts(cfg)
	local hosts = {}
	local seen = {}
	parse_ssh_file(cfg.ssh_config, seen, hosts)
	return hosts, seen
end

-- KDE Connect devices as { [stub_name] = id }; paired devices, reachable or not
local function get_kdeconnect_devices()
	local devices = {}
	for _, flag in ipairs({ "-l", "-a" }) do
		local out = Command("kdeconnect-cli"):arg(flag):arg("--id-name-only"):output()
		if out and out.stdout then
			for line in out.stdout:gmatch("[^\r\n]+") do
				local id, name = line:match("^(%S+)%s+(.+)$")
				if id and name then
					devices[(name:gsub("/", "_"))] = id
				end
			end
		end
	end
	return devices
end

local function kdc(id, method)
	local out = Command("qdbus6")
		:arg("org.kde.kdeconnect")
		:arg("/modules/kdeconnect/devices/" .. id .. "/sftp")
		:arg("org.kde.kdeconnect.device.sftp." .. method)
		:output()
	return out and out.stdout and out.stdout:gsub("%s+$", "") or ""
end

-- Same idle rule as the sftp watchdog, but unmounts through kdeconnectd.
-- A lock dir in $XDG_RUNTIME_DIR keeps one watchdog per device; it is removed when the watchdog exits.
local function start_kdc_watchdog(id, mp, timeout_sec)
	if timeout_sec <= 0 then
		return
	end
	local lock = (os.getenv("XDG_RUNTIME_DIR") or "/tmp") .. "/remote-mount-kdc-" .. id
	local script = [[trap 'rmdir "$4"' EXIT; idle=0; while [ $idle -lt $3 ]; do sleep 15; mountpoint -q "$1" || exit 0; if ls -l /proc/[0-9]*/cwd /proc/[0-9]*/fd/* 2>/dev/null | grep -qF "$1"; then idle=0; else idle=$((idle+15)); fi; done; qdbus6 org.kde.kdeconnect /modules/kdeconnect/devices/$2/sftp org.kde.kdeconnect.device.sftp.unmount]]
	local cmd = string.format(
		"mkdir '%s' 2>/dev/null && setsid sh -c \"$0\" kdc-watchdog '%s' '%s' %d '%s' >/dev/null 2>&1 &",
		lock, mp, id, timeout_sec, lock
	)
	Command("sh"):arg("-c"):arg(cmd):arg(script):status()
end

local function sync_kdeconnect_stubs(cfg)
	if not cfg.kdeconnect_dir or cfg.kdeconnect_dir == "" then
		return
	end
	Command("mkdir"):arg("-p"):arg(cfg.kdeconnect_dir):status()
	for name, _ in pairs(get_kdeconnect_devices()) do
		Command("mkdir"):arg("-p"):arg(cfg.kdeconnect_dir .. "/" .. name):status()
	end
end

local function sync_stubs()
	local cfg = get_config()
	sync_kdeconnect_stubs(cfg)
	Command("mkdir"):arg("-p"):arg(cfg.sftp_dir):status()
	local ssh_hosts, valid_hosts = get_ssh_hosts(cfg)

	for _, host in ipairs(ssh_hosts) do
		Command("mkdir"):arg("-p"):arg(cfg.sftp_dir .. "/" .. host):status()
	end

	if cfg.clean_stale ~= false then
		local out = Command("ls"):arg("-1A"):arg(cfg.sftp_dir):output()
		if out and out.stdout then
			for raw_item in out.stdout:gmatch("[^\r\n]+") do
				local item = raw_item:gsub("%s+$", "")
				if item ~= "" and not valid_hosts[item] then
					local stale_path = cfg.sftp_dir .. "/" .. item
					if is_mounted(stale_path) then
						Command("fusermount"):arg("-u"):arg("-z"):arg(stale_path):status()
					end
					Command("rm"):arg("-rf"):arg(stale_path):status()
				end
			end
		end
	end

	Command("mkdir"):arg("-p"):arg(cfg.webdav_dir):status()
	for _, remote in ipairs(cfg.webdav_remotes or {}) do
		if remote and remote ~= "" then
			Command("mkdir"):arg("-p"):arg(cfg.webdav_dir .. "/" .. remote):status()
		end
	end
end

local function do_unmount(name, path)
	if not is_mounted(path) then
		return
	end

	Command("fusermount"):arg("-u"):arg("-z"):arg(path):status()
	ya.notify({
		title = "Remote Mount",
		content = "Unmounted: " .. name,
		timeout = 2,
		level = "info",
	})
end

local function get_remote_home(host, mount_path)
	local out = Command("ssh"):arg("-G"):arg(host):output()
	local user = nil
	if out and out.stdout then
		user = out.stdout:match("\nuser%s+(%S+)") or out.stdout:match("^user%s+(%S+)")
	end

	local target = (user == "root" and (mount_path .. "/root"))
		or (user and user ~= "" and (mount_path .. "/home/" .. user))
	if target then
		local cha, _ = fs.cha(Url(target))
		if cha and cha.is_dir then
			return target
		end
	end

	return mount_path
end

local function do_mount(name, path, is_webdav, cfg)
	if is_mounted(path) then
		return true
	end

	ya.notify({
		title = "Remote Mount",
		content = "Mounting " .. name .. "...",
		timeout = 3,
		level = "info",
	})

	local timeout_sec = tonumber(cfg.idle_timeout) or 600
	local connect_sec = tonumber(cfg.connect_timeout) or 5
	local cache_mode = cfg.vfs_cache_mode or "full"

	local rclone_cmd
	if is_webdav then
		rclone_cmd = string.format(
			"rclone mount '%s:' '%s' --vfs-cache-mode %s --allow-non-empty --daemon",
			name,
			path,
			cache_mode
		)
	else
		rclone_cmd = string.format(
			"rclone mount :sftp:/ '%s' --sftp-ssh 'ssh -o ConnectTimeout=%d %s' --vfs-cache-mode %s --allow-non-empty --daemon",
			path,
			connect_sec,
			name,
			cache_mode
		)
	end

	local output, err = Command("sh"):arg("-c"):arg(rclone_cmd):output()
	if not (output and output.status and output.status.success) then
		local err_msg = (output and output.stderr and output.stderr ~= "" and output.stderr)
			or tostring(err or "mount command failed")
		ya.notify({
			title = "Remote Mount",
			content = "Mount failed: " .. err_msg:gsub("[\r\n]+", " "):sub(1, 100),
			timeout = 5,
			level = "error",
		})
		return false
	end

	for _ = 1, 20 do
		if is_mounted(path) then
			if timeout_sec > 0 then
				local watchdog_sh = string.format(
					"setsid sh -c 'idle=0; while [ $idle -lt %d ]; do sleep 15; if ! mountpoint -q \"%s\"; then exit 0; fi; if ls -l /proc/[0-9]*/cwd 2>/dev/null | grep -qF \"%s\" || ls -l /proc/[0-9]*/fd/* 2>/dev/null | grep -qF \"%s\"; then idle=0; else idle=$((idle+15)); fi; done; fusermount -u -z \"%s\"' >/dev/null 2>&1 &",
					timeout_sec,
					path,
					path,
					path,
					path
				)
				Command("sh"):arg("-c"):arg(watchdog_sh):status()
			end

			ya.notify({
				title = "Remote Mount",
				content = "Mounted: " .. name,
				timeout = 2,
				level = "info",
			})
			return true
		end
		ya.sleep(0.25)
	end

	Command("fusermount"):arg("-u"):arg("-z"):arg(path):status()
	ya.notify({
		title = "Remote Mount",
		content = "Mount timed out for " .. name,
		timeout = 3,
		level = "warn",
	})
	return false
end

local function handle_cd()
	local cfg = get_config()
	local cwd = get_cwd():gsub("/+$", "")
	if cwd == "" then
		return
	end

	local sftp_parent = cfg.sftp_dir:match("^(.+)/[^/]+$") or ""
	if cwd == cfg.sftp_dir or cwd == cfg.webdav_dir or cwd == cfg.kdeconnect_dir or (sftp_parent ~= "" and cwd == sftp_parent) then
		sync_stubs()
		return
	end

	-- KDE Connect stub: mount through kdeconnectd (random port/password each time), then jump to the real mount
	local kdc_name = cfg.kdeconnect_dir and cwd:match("^" .. escape_pattern(cfg.kdeconnect_dir) .. "/([^/]+)$")
	if kdc_name then
		local id = get_kdeconnect_devices()[kdc_name]
		if not id then
			return
		end
		ya.notify({ title = "Remote Mount", content = "Mounting " .. kdc_name .. "...", timeout = 3, level = "info" })
		if kdc(id, "mountAndWait") ~= "true" then
			local err = kdc(id, "getMountError")
			ya.notify({
				title = "Remote Mount",
				content = "Mount failed: " .. (err ~= "" and err or "device offline? unlock the phone and enable file browsing"),
				timeout = 5,
				level = "error",
			})
			return
		end
		local mp = kdc(id, "mountPoint")
		if mp ~= "" then
			start_kdc_watchdog(id, mp, tonumber(cfg.idle_timeout) or 600)
			local target = mp .. "/" .. (cfg.kdeconnect_path or "")
			-- mountAndWait can return just before the sshfs tree is browsable (e.g. right after an unmount)
			for _ = 1, 20 do
				local cha = fs.cha(Url(target))
				if cha and cha.is_dir then
					break
				end
				ya.sleep(0.25)
			end
			ya.emit("cd", { target, raw = true, no_dummy = true })
		end
		return
	end

	local esc_sftp = escape_pattern(cfg.sftp_dir)
	local esc_webdav = escape_pattern(cfg.webdav_dir)

	local active_path = nil
	local active_name = nil
	local is_webdav = false

	local sftp_host = cwd:match("^" .. esc_sftp .. "/([^/]+)")
	if sftp_host then
		active_name = sftp_host
		active_path = cfg.sftp_dir .. "/" .. sftp_host
		is_webdav = false
	end

	local dav_remote = cwd:match("^" .. esc_webdav .. "/([^/]+)")
	if dav_remote then
		active_name = dav_remote
		active_path = cfg.webdav_dir .. "/" .. dav_remote
		is_webdav = true
	end

	if active_path and active_name then
		local mounting = get_state("mounting") or {}
		local mounted_now = is_mounted(active_path)

		if not mounted_now and not mounting[active_path] then
			mounting[active_path] = true
			set_state("mounting", mounting)

			local ok = do_mount(active_name, active_path, is_webdav, cfg)

			mounting[active_path] = nil
			set_state("mounting", mounting)

			if ok then
				local target = cwd
				if not is_webdav and cwd == active_path and cfg.jump_remote_home ~= false then
					target = get_remote_home(active_name, active_path)
				end
				ya.emit("cd", { target, raw = true, no_dummy = true })
			end
		end
	end
end

function M:setup(opts)
	local cfg = {}
	for k, v in pairs(DEFAULT_CONFIG) do
		cfg[k] = v
	end
	if type(opts) == "table" then
		for k, v in pairs(opts) do
			cfg[k] = v
		end
	end

	if type(cfg.webdav_remotes) == "string" then
		cfg.webdav_remotes = { cfg.webdav_remotes }
	end

	set_state("config", cfg)
	set_state("mounting", {})

	sync_stubs()

	ps.sub("cd", function()
		ya.emit("plugin", { "remote-mount", "on-cd" })
	end)
end

function M:entry(job)
	local action = (job.args and job.args[1]) or "on-cd"

	if action == "on-cd" then
		handle_cd()
	elseif action == "sync" then
		sync_stubs()
		local cfg = get_config()
		local ssh_hosts = get_ssh_hosts(cfg)
		ya.notify({
			title = "Remote Mount",
			content = string.format("Synced %d hosts in %s", #ssh_hosts, cfg.sftp_dir),
			timeout = 2,
			level = "info",
		})
	elseif action == "unmount-all" then
		local cfg = get_config()
		local mounted = get_mounted_paths(cfg)
		for p, _ in pairs(mounted) do
			local name = p:match("/([^/]+)$") or p
			do_unmount(name, p)
		end
		-- KDE Connect mounts (their idle watchdogs exit on their own once the mount is gone)
		for name, id in pairs(get_kdeconnect_devices()) do
			if kdc(id, "isMounted") == "true" then
				kdc(id, "unmount")
				ya.notify({ title = "Remote Mount", content = "Unmounted: " .. name, timeout = 2, level = "info" })
			end
		end
	end
end

return M
