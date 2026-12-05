-- lvim-dashboard.render: the dashboard RENDER ENGINE: turn the declarative `sections` tree (config.sections) into a laid-
-- out buffer. The pipeline is resolve → format → layout → paint:
--   • resolve  — flatten the section tree (functions, `{ section = … }` built-ins, nested arrays, titles,
--                gap/padding) into one flat list of ITEMS;
--   • format   — each item becomes a BLOCK of lines: a left ICON, a centre field (header/title/desc/file/
--                free text) and a right KEY/LABEL, aligned to the pane width, with top/bottom padding;
--   • layout   — items are distributed into side-by-side PANES (by `item.pane`), as many as fit the window;
--   • paint    — the panes are merged horizontally, centred in the window, written to the buffer, and the
--                per-chunk highlights applied as extmarks. Each actionable item records its on-screen row/col
--                so the chassis can place keymaps + snap the cursor.
-- No snacks code — an independent implementation of the same model.
--
---@module "lvim-dashboard.render"

local api = vim.api
local config = require("lvim-dashboard.config")
local sections = require("lvim-dashboard.sections")
local iconlib = require("lvim-utils.icons")

local M = {}

-- ─── small helpers ────────────────────────────────────────────────────────────

--- Resolve a short hl key ("icon"/"key"/"desc"/…) to its group via `config.hl`; a full group name
--- (e.g. "Title") passes through unchanged; nil stays nil.
---@param self table
---@param name string?
---@return string?
local function rhl(self, name)
    if not name then
        return nil
    end
    return (self.opts.hl or {})[name] or name
end

--- Display width of a string.
---@param s string
---@return integer
local function dw(s)
    return vim.fn.strdisplaywidth(s or "")
end

--- Normalise a `text` value into a flat list of CHUNKS `{ [1]=str, hl?, width? }`.
---@param t string|table
---@return table[]
local function norm(t)
    if type(t) == "string" then
        return { { t } }
    end
    if type(t[1]) == "string" then
        return { t } -- a single chunk { str, hl=… }
    end
    return t -- already a list of chunks
end

--- Split chunks into LINES on embedded "\n" (so a multi-line banner becomes multiple lines). Returns a list
--- of lines, each a list of chunks.
---@param text string|table
---@return table[][]
local function to_lines(text)
    local chunks = norm(text)
    local lines = { {} }
    for _, ch in ipairs(chunks) do
        local s = ch[1] or ""
        if s:find("\n", 1, true) then
            local parts = vim.split(s, "\n", { plain = true })
            for i, part in ipairs(parts) do
                if i > 1 then
                    lines[#lines + 1] = {}
                end
                local c = { part }
                for k, v in pairs(ch) do
                    if k ~= 1 then
                        c[k] = v
                    end
                end
                lines[#lines][#lines[#lines] + 1] = c
            end
        else
            lines[#lines][#lines[#lines] + 1] = ch
        end
    end
    return lines
end

--- A chunk list → `{ str, marks = { {start_col, end_col, hl}, … } }` (byte columns within `str`).
---@param chunks table[]
---@return { str: string, marks: table[] }
local function flat(chunks)
    local str, marks = "", {}
    for _, ch in ipairs(chunks) do
        local s = ch[1] or ""
        if ch.hl and s ~= "" then
            marks[#marks + 1] = { #str, #str + #s, ch.hl }
        end
        str = str .. s
    end
    return { str = str, marks = marks }
end

-- ─── field formatting ─────────────────────────────────────────────────────────

--- A UI glyph chunk (a menu / title icon, `"<glyph> "`) as lvim-icons shows it: in "material" mode the glyph
--- becomes its 2-cell image painted with the image's own group (its fg is the image id). The blank after it is
--- KEPT: it is the only gap between a section title's icon and its text (dropped, "Recent Files" touched its
--- icon). Every icon of a list becomes an image the same way, so the rows stay aligned with each other. Any
--- other mode hands the chunk back untouched.
---@param ch table  a chunk `{ str, hl = … }`
---@return table
local function ui_icon_chunk(ch)
    local text = ch[1]
    local t, h, img = iconlib.ui_text(text, ch.hl)
    if not img then
        return ch
    end
    local out = vim.deepcopy(ch)
    out[1] = t
    out.hl = (ch.hl and iconlib.on_bg({ image = true, hl = h }, ch.hl)) or h
    return out
end

-- Fallback glyphs for when nvim-web-devicons is NOT ready yet — the dashboard auto-opens early in startup,
-- before the lazy devicons plugin has run its setup(), so get_icon returns nil then. A directory always uses
-- the folder glyph (devicons is file-oriented). Sourced from config.icons (the live config).

--- The icon chunk for a file/directory item: the per-type devicon when available, else a generic file/folder
--- glyph (so a row always has an icon).
---@param self table
---@param file string
---@param kind string  "file" | "directory"
---@return table
local function devicon(self, file, kind)
    local icons = config.icons
    if kind == "directory" then
        return ui_icon_chunk({ icons.directory .. " ", hl = rhl(self, (self.opts.hl or {}).dir_icon and "dir_icon" or "icon") })
    end
    local r = iconlib.get(file, { provider = config.icon_provider, color_mode = config.icon_color_mode })
    if r.glyph and r.glyph ~= "" then
        return { r.glyph .. " ", hl = r.hl ~= "" and r.hl or rhl(self, "icon") }
    end
    return ui_icon_chunk({ icons.file .. " ", hl = rhl(self, "icon") })
end

--- Free text (`item.text`) lines with every chunk that is ONE glyph (blanks around it allowed) drawn as its
--- lvim-icons image in "material" — so an icon a line carries as its own chunk (the footer's bolt, the meta
--- line's icons) is an image of the same size as the menu's. Chunk hl keys are resolved first.
---@param self table
---@param lines table[][]
---@return table[][]
local function text_lines(self, lines)
    for _, ln in ipairs(lines) do
        for i, ch in ipairs(ln) do
            ch.hl = rhl(self, ch.hl)
            if type(ch[1]) == "string" then
                ln[i] = ui_icon_chunk(ch)
            end
        end
    end
    return lines
end

--- A `file` item → a shortened path split into a dimmed DIR chunk + a bright FILE chunk.
---@param self table
---@param item table
---@return table[]
local function format_file(self, item)
    local path = vim.fn.fnamemodify(item.file, ":~")
    local maxw = self.opts.width - (item.indent or 0) - 6
    if dw(path) > maxw then
        path = vim.fn.pathshorten(path)
    end
    local dir = vim.fn.fnamemodify(path, ":h")
    local name = vim.fn.fnamemodify(path, ":t")
    dir = (dir == "." or dir == "") and "" or (dir .. "/")
    return { { dir, hl = rhl(self, "dir") }, { name, hl = rhl(self, "file") } }
end

--- Format `item[field]` into chunks (+ its alignment). Applies `config.formats[field]`: a template
--- `{ "%s", align?, width?, hl? }` (substitute the value into `%s`), a `fun(item, ctx)` (returns text), or —
--- absent — the raw value highlighted with the field's group. Special: `file`, and `icon` for a file item.
---@param self table
---@param item table
---@param field string
---@return table[] chunks, string? align
local function format_field(self, item, field)
    if field == "file" then
        return format_file(self, item), nil
    end
    local val = item[field]
    if field == "icon" and item.file and (val == "file" or val == "directory") then
        return { devicon(self, item.file, val) }, nil
    end
    local fmt = (self.opts.formats or {})[field]
    local chunks, align
    if type(fmt) == "function" then
        chunks = norm(fmt(item, { width = self.opts.width }))
    elseif type(fmt) == "table" then
        local str = (fmt[1] or "%s"):gsub("%%s", tostring(val))
        chunks, align = { { str, hl = rhl(self, fmt.hl or field), width = fmt.width } }, fmt.align
    else
        chunks = { { tostring(val), hl = rhl(self, field) } }
    end
    if field == "icon" then
        -- a literal glyph icon: an image in lvim-icons' "material" mode (unchanged otherwise)
        local out = {}
        for i, ch in ipairs(chunks) do
            out[i] = type(ch[1]) == "string" and ui_icon_chunk(ch) or ch
        end
        chunks = out
    end
    return chunks, align
end

-- ─── item → block of rendered lines ───────────────────────────────────────────

--- `item.padding` → `{ bottom, top }` (a number = bottom only).
---@param item table
---@return integer[]
local function padding(item)
    local p = item.padding
    if type(p) == "table" then
        return { p[1] or 0, p[2] or 0 }
    elseif type(p) == "number" then
        return { p, 0 }
    end
    return { 0, 0 }
end

--- Compose one rendered line: `indent + left + (aligned centre) + right`, exactly `width` wide.
---@param self table
---@param indent integer
---@param left table[]
---@param center table[]
---@param right table[]
---@param align string
---@return { str: string, marks: table[] }
local function compose(self, indent, left, center, right, align)
    local width = self.opts.width
    local function w(cs)
        local n = 0
        for _, c in ipairs(cs) do
            n = n + dw(c[1] or "")
        end
        return n
    end
    local lw, cw, rw = w(left), w(center), w(right)
    local avail = math.max(0, width - indent - lw - rw)
    local before, after = 0, 0
    if align == "center" then
        before = math.max(0, math.floor((avail - cw) / 2))
        after = math.max(0, avail - cw - before)
    elseif align == "right" then
        before = math.max(0, avail - cw)
    else
        after = math.max(0, avail - cw)
    end
    local chunks = {}
    if indent > 0 then
        chunks[#chunks + 1] = { string.rep(" ", indent) }
    end
    vim.list_extend(chunks, left)
    if before > 0 then
        chunks[#chunks + 1] = { string.rep(" ", before) }
    end
    vim.list_extend(chunks, center)
    if after > 0 then
        chunks[#chunks + 1] = { string.rep(" ", after) }
    end
    vim.list_extend(chunks, right)
    return flat(chunks)
end

--- Render one item into a list of `{ str, marks }` lines (already padded to the pane width).
---@param self table
---@param item table
---@return { str: string, marks: table[] }[]
function M.render_item(self, item)
    local indent = item.indent or 0
    local pad = padding(item)

    -- LEFT: the icon (+ a trailing gap)
    local left = {}
    if item.icon and item.icon ~= "" then
        left = format_field(self, item, "icon")
        -- a menu row (icon + a command description) gets one extra space between the glyph and the name, so
        -- the label breathes; file/title rows keep the tight single gap.
        if item.desc then
            left[#left + 1] = { " " }
        end
    end

    -- RIGHT: an explicit label, else the key shortcut
    local right = {}
    if item.label then
        right = { { tostring(item.label), hl = rhl(self, "desc") } }
    elseif item.key then
        right = { { item.key, hl = rhl(self, "key") } }
    end

    -- CENTRE: free text, else the first present field
    local lines, align = nil, item.align or "left"
    if item.text ~= nil then
        -- resolve short hl keys ("special"/"footer"/…) on free-text chunks (the field path resolves its own),
        -- and draw a chunk that is one glyph as its image
        lines = text_lines(self, to_lines(item.text))
    else
        for _, f in ipairs({ "header", "footer", "title", "desc", "file" }) do
            if item[f] ~= nil then
                local chunks, falign = format_field(self, item, f)
                lines = to_lines(chunks)
                align = item.align or falign or "left"
                break
            end
        end
    end
    lines = lines or { {} }

    local out = {}
    local blank = { str = string.rep(" ", self.opts.width), marks = {} }
    for _ = 1, pad[2] do
        out[#out + 1] = blank
    end
    for li, cline in ipairs(lines) do
        local L = (li == 1) and left or {}
        local R = (li == 1) and right or {}
        out[#out + 1] = compose(self, indent, L, cline, R, align)
    end
    for _ = 1, pad[1] do
        out[#out + 1] = blank
    end
    return out
end

-- ─── resolve the section tree → flat items ────────────────────────────────────

--- Whether an item is enabled (`enabled` may be a `fun(opts)`; nil/true = on).
---@param self table
---@param item table
---@return boolean
local function enabled(self, item)
    local e = item.enabled
    if type(e) == "function" then
        return e(self.opts) and true or false
    end
    return e == nil or e == true
end

--- Add `(bottom, top)` to an item's padding (accumulates into `{ bottom, top }`).
---@param item table
---@param bottom integer
---@param top integer
local function add_pad(item, bottom, top)
    local p = padding(item)
    item.padding = { p[1] + (bottom or 0), p[2] + (top or 0) }
end

--- After a SECTION's children were appended to `out[first..#out]`: insert its title row, then spread `gap`
--- between children + `padding` above the first / below the last.
---@param section table
---@param out table[]
---@param first integer
local function decorate(section, out, first)
    local last = #out
    if last < first then
        return -- no children produced
    end
    if section.title then
        -- A nested list (`title_indent` to the left of `indent`) puts its icons under the title TEXT. Its
        -- `indent` is written for a glyph title icon; an image one is wider and pushes the text right, so the
        -- list moves with it.
        if section.title_indent and section.icon and section.icon ~= "" then
            local extra = dw(ui_icon_chunk({ section.icon })[1]) - dw(section.icon)
            if extra > 0 and (section.indent or 0) > section.title_indent then
                for i = first, last do
                    out[i].indent = (out[i].indent or 0) + extra
                end
            end
        end
        table.insert(out, first, {
            title = section.title,
            icon = section.icon,
            pane = section.pane,
            -- the title sits at `title_indent` if given (so it can sit to the LEFT of its list, which keeps
            -- its own `indent` — the nested-list look); otherwise it shares the list's indent.
            indent = section.title_indent or section.indent,
            action = section.action,
            key = section.key,
            label = section.label,
        })
        section.action, section.key, section.label = nil, nil, nil
        last = last + 1
    end
    if section.gap then
        for i = first, last - 1 do
            add_pad(out[i], section.gap, 0)
        end
    end
    if section.padding then
        local p = type(section.padding) == "table" and section.padding or { section.padding, section.padding }
        add_pad(out[first], 0, p[2] or p[1])
        add_pad(out[last], p[1], 0)
    end
end

--- Recursively flatten a section into `out` (the flat item list). A section is a function (called with self),
--- a `{ section = "<built-in>" }` reference, a nested array, or a leaf item. Children inherit indent / align /
--- pane from their parent.
---@param self table
---@param section any
---@param out? table[]
---@param parent? table
---@return table[]
function M.resolve(self, section, out, parent)
    out = out or {}
    if section == nil then
        return out
    end
    if type(section) == "function" then
        return M.resolve(self, section(self), out, parent)
    end
    if type(section) ~= "table" then
        return out
    end
    if parent then
        section.indent = section.indent or parent.indent
        section.align = section.align or parent.align
        section.pane = section.pane or parent.pane
    end
    if not enabled(self, section) then
        return out
    end
    if section.section then -- a built-in section generator
        local gen = sections[section.section]
        if gen then
            local first = #out + 1
            M.resolve(self, gen(section), out, section)
            -- A `{ section = "…" }` REFERENCE with no title of its own: decorate() would relocate the spec's
            -- action/key/label onto an inserted title row and forwards icon/desc to nothing at all — so a keyed
            -- ref like `{ section = "session", key = "s", desc = "Restore" }` (session returns a bare
            -- `{ action = … }`) renders a BLANK actionable row. When the generator produced exactly one item and
            -- there is no title, forward the spec's presentational fields onto that item as defaults.
            if not section.title and #out == first then
                for _, f in ipairs({ "icon", "key", "desc", "label", "text", "action" }) do
                    if out[first][f] == nil then
                        out[first][f] = section[f]
                    end
                end
            end
            decorate(section, out, first)
        end
        return out
    end
    if section[1] ~= nil then -- a nested array of children
        local first = #out + 1
        for _, child in ipairs(section) do
            M.resolve(self, child, out, section)
        end
        decorate(section, out, first)
        return out
    end
    out[#out + 1] = section -- a leaf item
    return out
end

-- ─── layout + paint ───────────────────────────────────────────────────────────

--- Distribute `self.items` into side-by-side panes (by `item.pane`), capped at how many panes fit the window.
---@param self table
local function layout(self)
    local win_w = api.nvim_win_get_width(self.win)
    local W, gap = self.opts.width, self.opts.pane_gap
    local max_panes = math.max(1, math.floor((win_w + gap) / (W + gap)))
    local by_pane, max_req = {}, 1
    for _, item in ipairs(self.items) do
        if not item.hidden then
            max_req = math.max(max_req, item.pane or 1)
            local p = ((item.pane or 1) - 1) % max_panes + 1
            by_pane[p] = by_pane[p] or {}
            table.insert(by_pane[p], item)
        end
    end
    self.panes = {}
    for i = 1, max_panes do
        if by_pane[i] then
            self.panes[#self.panes + 1] = by_pane[i]
        end
    end
    -- COLLAPSED = the window is too narrow for the multi-column layout, so every section stacked into one pane.
    -- The paint then shrinks the single column to its natural width so it centres tightly (rather than the short
    -- rows hugging the left of a full pane-width block).
    self._collapsed = (max_panes == 1) and (max_req > 1)
end

--- Sum the display width of a chunk list.
---@param cs table[]
---@return integer
local function chunks_w(cs)
    local n = 0
    for _, c in ipairs(cs) do
        n = n + dw(c[1] or "")
    end
    return n
end

--- The NATURAL (unpadded) display width of an item's rendered row: indent + icon + widest centre line + a gap
--- + the right label/key. Used to shrink the single stacked column to its content so it centres tightly.
---@param self table
---@param item table
---@return integer
local function natural_width(self, item)
    local indent = item.indent or 0
    local left = {}
    if item.icon and item.icon ~= "" then
        left = format_field(self, item, "icon")
        if item.desc then
            left[#left + 1] = { " " }
        end
    end
    local right = 0
    if item.label then
        right = dw(tostring(item.label))
    elseif item.key then
        right = dw(item.key)
    end
    local lines
    if item.text ~= nil then
        lines = text_lines(self, to_lines(item.text)) -- measured as drawn (an image icon is two cells)
    else
        for _, f in ipairs({ "header", "footer", "title", "desc", "file" }) do
            if item[f] ~= nil then
                lines = to_lines((format_field(self, item, f)))
                break
            end
        end
    end
    lines = lines or { {} }
    local center = 0
    for _, ln in ipairs(lines) do
        center = math.max(center, chunks_w(ln))
    end
    local lw = chunks_w(left)
    -- a small gap between content and a right-hand key/label (matches the "breathing" gap in the paint)
    local gap = (right > 0 and (lw + center) > 0) and 3 or 0
    return indent + lw + center + gap + right
end

--- Lay out (panes) and PAINT the already-resolved `self.items` into the buffer. Sets `self.panes` /
--- `self.lines` / `self.row` and records each item's on-screen `_row` (0-based) + `_col` (byte) for the
--- chassis. (Run AFTER autokeys are assigned, so each row shows its key.)
---@param self table
function M.paint(self)
    layout(self)

    local gap = self.opts.pane_gap
    local win_w = api.nvim_win_get_width(self.win)
    local win_h = api.nvim_win_get_height(self.win)

    -- Effective pane width. Start from the configured `width`, then WIDEN it to the widest natural row so a
    -- header / banner / long row wider than `width` is not overflowed off-centre (it would spill past the pane
    -- and shift a beside-pane). When the sections have COLLAPSED into one stacked column (a narrow window),
    -- SHRINK to the content instead so the single column centres TIGHTLY — otherwise the short / left-aligned
    -- rows hug the left edge of a full-width block and the whole thing reads as left-aligned. Either way, clamp
    -- so all panes still fit the window. Applied through an opts PROXY so the live config table is never mutated.
    local real_opts = self.opts
    local widest = 1
    for _, pane in ipairs(self.panes) do
        for _, item in ipairs(pane) do
            widest = math.max(widest, natural_width(self, item))
        end
    end
    local W = self.opts.width
    if self._collapsed then
        -- +2 breathing room so a right-aligned key/number never touches the content (the path shortening makes
        -- the natural width measured at the full width differ slightly from the re-shortened path at `eff`).
        W = widest + 2
    else
        W = math.max(W, widest)
    end
    -- clamp so #panes columns + the inter-pane gaps still fit the window
    local n_panes = math.max(1, #self.panes)
    local max_W = math.max(1, math.floor((win_w - (n_panes - 1) * gap) / n_panes))
    W = math.max(1, math.min(W, max_W))
    if W ~= real_opts.width then
        self.opts = setmetatable({ width = W }, { __index = real_opts })
    end

    -- render each pane to a list of lines; remember each item's content row + which item anchors each row (so
    -- the merge below can record that item's on-screen byte cell, for the active-row highlight).
    local pane_lines, pane_anchor, max_h = {}, {}, 0
    for _, pane in ipairs(self.panes) do
        local lines, anchor = {}, {}
        for _, item in ipairs(pane) do
            -- anchor on the item's first CONTENT line, skipping its top padding (so the cursor lands on the
            -- text, not the blank padding row above it — e.g. the first key of a `padding`-ed section).
            item._prow = #lines + padding(item)[2]
            anchor[item._prow + 1] = item -- 1-based pane-line index of the content row
            for _, l in ipairs(M.render_item(self, item)) do
                lines[#lines + 1] = l
            end
        end
        pane_lines[#pane_lines + 1] = lines
        pane_anchor[#pane_anchor + 1] = anchor
        max_h = math.max(max_h, #lines)
    end
    self.opts = real_opts -- restore the live config; `W` (local) carries the effective width from here on

    local total_w = #self.panes * W + math.max(0, #self.panes - 1) * gap
    local left = self.opts.col or math.max(0, math.floor((win_w - total_w) / 2))
    local top = self.opts.row or math.max(0, math.floor((win_h - max_h) / 2))
    self.row = top

    -- pane → horizontal offset of its content within a merged line
    local pane_off = {}
    for pi = 1, #self.panes do
        pane_off[pi] = left + (pi - 1) * (W + gap)
    end

    -- merge panes horizontally, prepend the vertical centring blanks, collect extmarks
    local out_lines, extmarks = {}, {}
    for _ = 1, top do
        out_lines[#out_lines + 1] = ""
    end
    for row = 1, max_h do
        local str = string.rep(" ", left)
        local marks = {}
        for pi, lines in ipairs(pane_lines) do
            if pi > 1 then
                str = str .. string.rep(" ", gap)
            end
            local l = lines[row] or { str = string.rep(" ", W), marks = {} }
            local off = #str
            for _, m in ipairs(l.marks) do
                marks[#marks + 1] = { off + m[1], off + m[2], m[3] }
            end
            str = str .. l.str
            -- the byte cell [start, end) of the item anchored on this pane row — for the active-row highlight
            local item = pane_anchor[pi][row]
            if item then
                item._hl = { off, #str }
            end
        end
        local buf_row = #out_lines -- 0-based
        out_lines[#out_lines + 1] = str
        for _, m in ipairs(marks) do
            extmarks[#extmarks + 1] = { buf_row, m[1], m[2], m[3] }
        end
    end

    -- record each item's on-screen position (first line) + its pane index, for keymaps + cursor nav. The
    -- cursor column must be a BYTE offset: `_hl[1]` is the byte start of the item's cell on its row (which
    -- accounts for multi-byte content in earlier panes, e.g. the logo), so use it — NOT the display-column
    -- pane offset, which would land the cursor mid-glyph in the previous pane.
    for pi, pane in ipairs(self.panes) do
        for _, item in ipairs(pane) do
            item._row = top + (item._prow or 0) -- 0-based buffer row
            item._pane = pi
            if item._hl then
                item._col = item._hl[1] + (item.indent or 0)
            else
                item._col = pane_off[pi] + (item.indent or 0)
            end
        end
    end

    -- write the buffer + extmarks
    vim.bo[self.buf].modifiable = true
    api.nvim_buf_set_lines(self.buf, 0, -1, false, out_lines)
    vim.bo[self.buf].modifiable = false
    api.nvim_buf_clear_namespace(self.buf, self.ns, 0, -1)
    for _, e in ipairs(extmarks) do
        pcall(api.nvim_buf_set_extmark, self.buf, self.ns, e[1], e[2], { end_col = e[3], hl_group = e[4] })
    end
    self.lines = out_lines
end

return M
