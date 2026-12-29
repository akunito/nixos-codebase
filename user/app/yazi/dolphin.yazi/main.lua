
local letter_at = 0

local function notify(content, level)
	ya.notify { title = "Yazi", content = content, level = level or "warn", timeout = 6 }
end

local function in_trash() return cx.active.current.cwd.spec.scheme == "trash" end

local function targets()
	local n = #cx.active.selected
	if n == 0 then
		return { cx.active.current.hovered }
	end

	local files, all = cx.active.current.files, {}
	for i = 1, #files do
		if files[i]:is_selected() then
			all[#all + 1] = files[i]
			if #all == n then
				return all
			end
		end
	end
	notify("Some marked files are not visible here: nothing was done. Esc clears the marks.")
end

local tasks = ya.sync(function() return cx.tasks.summary.total, cx.tasks.summary.failed end)

local function watch(files)
	local urls, before = {}, cx.tasks.summary.failed
	for i, f in ipairs(files) do
		urls[i] = f.url
	end

	ya.async(function()
		local last
		for i = 1, 7200 do
			ya.sleep(0.5)
			local total, failed = tasks()
			if failed > before then
				local left = {}
				for _, url in ipairs(urls) do
					if fs.cha(url, false) then
						left[#left + 1] = url
					end
				end
				if #left == 0 then
					return
				elseif #left == last then
					local more = #left > 1 and string.format(" and %d more", #left - 1) or ""
					return notify("Could not be moved to the trash, still in its place:\n" .. tostring(left[1]) .. more .. "\nThe reason: w, Enter", "error")
				end
				urls, last = left, #left
			elseif i > 2 and total == failed then
				return
			end
		end
	end)
end

local M = {}

function M.mark()
	ya.emit("toggle", {})
	ya.emit("arrow", { 1 })
end

local function extend(step)
	ya.emit("toggle", { state = "on" })
	ya.emit("arrow", { step })
	ya.emit("toggle", { state = "on" })
end

function M.down() extend(1) end
function M.up() extend(-1) end

function M.find()
	ya.emit("escape", { find = true })
	ya.emit("find", { smart = true })
end

local function open(interactive)
	local all = targets()
	for _, f in ipairs(all or {}) do
		if f.cha.is_orphan then
			return notify("Broken link: " .. f.name .. " points to " .. tostring(f.link_to) .. ", which does not exist.")
		end
	end
	if all then
		ya.emit("open", { interactive = interactive })
	end
end

function M.open()
	local h = cx.active.current.hovered
	if h and h.cha.is_dir then
		ya.emit("enter", {})
	else
		open(false)
	end
end

function M.menu() open(true) end

function M.delete()
	local all = targets()
	if not all or #all == 0 then
		return
	elseif in_trash() then
		ya.emit("remove", { permanently = true })
	else
		watch(all)
		ya.emit("remove", { force = true })
	end
end

function M.erase()
	if targets() then
		ya.emit("remove", { permanently = true })
	end
end

local function yank(cut)
	if in_trash() then
		notify("Nothing is copied or cut from the trash. Ctrl+Z restores it.")
	elseif targets() then
		ya.emit("yank", { cut = cut })
	end
end

function M.copy() yank(false) end
function M.cut() yank(true) end

local function writes(what, action, args)
	if in_trash() then
		notify("In the trash you cannot " .. what .. ".\nCtrl+Z restores, Delete deletes permanently.")
	else
		ya.emit(action, args)
	end
end

function M.paste() writes("paste", "paste", {}) end
function M.folder() writes("create", "create", { dir = true }) end

function M.rename()
	if targets() then
		writes("rename", "rename", { hovered = #cx.active.selected < 2, cursor = "before_ext" })
	end
end

function M.restore()
	if not in_trash() then
		notify("Nothing to undo here. Deleted files are in the trash (g t): there, Ctrl+Z restores them.")
	elseif targets() then
		ya.emit("shell", { "ya pub trash-restore --list %S" })
	end
end

function M.empty()
	ya.async(function()
		if not ya.confirm {
			pos = { "center", w = 60, h = 9 },
			title = ui.Line("Empty the trash?"):style(th.confirm.title),
			body = ui.Text { "Everything in it is deleted permanently,", "also what came from other disks." },
		} then
			return
		end
		local ok, err = fs.trash.empty()
		if not ok then
			notify("Could not empty the trash: " .. tostring(err), "error")
		end
		ya.emit("refresh", {})
	end)
end

function M.letter()
	local now = ya.time()
	if now - letter_at > 3 then
		notify("This key does nothing here: / and a name goes to a file, ? shows the key sheet", "info")
	end
	letter_at = now
end

local KEEPS_VISUAL = { mark = true, down = true, up = true, find = true, letter = true }

return {
	setup = function()
		ps.sub("ind-stash", function(opt)
			ya.emit("escape", { select = true })
			return opt
		end)
		function Entity:click(event, up)
			if not up and event.is_left then
				ya.emit("reveal", { self._file.url })
			end
		end
	end,

	entry = function(_, job)
		local name = job.args[1]
		if not cx.active.mode.is_normal and not KEEPS_VISUAL[name] then
			ya.emit("escape", { visual = true })
			return ya.emit("plugin", { "dolphin", name })
		end
		M[name]()
	end,
}
