-- Morning Substack Feed plugin for KOReader
-- Fast, low-RAM UI:
--   * Lazy-loads fetcher/JSON modules only when opened (zero boot overhead).
--   * Reuses the Menu widget on batch switches via switchItemTable (instant redraw).
--   * Uses ETag / If-None-Match conditional GET (304 = 0 bytes when unchanged).
--   * Registers a Dispatcher gesture action + contextual back-to-feed menu item.

local DataStorage = require("datastorage")
local Dispatcher = require("dispatcher")
local LuaSettings = require("luasettings")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local util = require("util")
local _ = require("gettext")

local DEFAULT_FEED_URL = "https://raw.githubusercontent.com/jxflx/morning-substack-feed/main/docs/feed.json"
local SETTINGS_FILE = DataStorage:getSettingsDir() .. "/morning_substack_feed.lua"
local CACHE_FILE = DataStorage:getDataDir() .. "/morning_substack_feed_cache.json"

local rapidjson_mod, fetcher_mod

local function getRapidJson()
    if not rapidjson_mod then
        rapidjson_mod = require("rapidjson")
    end
    return rapidjson_mod
end

local function getFetcher()
    if not fetcher_mod then
        fetcher_mod = require("article_fetcher")
    end
    return fetcher_mod
end

local function stripNulls(t)
    if type(t) ~= "table" then return t end
    local rj_null = getRapidJson().null
    for k, v in pairs(t) do
        if v == rj_null or type(v) == "userdata" then
            t[k] = nil
        elseif type(v) == "table" then
            stripNulls(v)
        end
    end
    return t
end

local function asNumber(v) return type(v) == "number" and v or nil end
local function asString(v) return type(v) == "string" and v or nil end

local MorningSubstackFeed = WidgetContainer:extend{
    name = "morningsubstackfeed",
    is_doc_only = false,
}

function MorningSubstackFeed:init()
    self.settings = LuaSettings:open(SETTINGS_FILE)
    self.plugin_dir = self.path or (DataStorage:getDataDir() .. "/plugins/morningsubstackfeed.koplugin")
    self.download_dir = self:getDownloadDir()
    self.batch_index = self.settings:readSetting("batch_index", 0)
    self.feed = nil
    self.menu = nil
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
end

function MorningSubstackFeed:onDispatcherRegisterActions()
    Dispatcher:registerAction("morning_substack_feed", {
        category = "none",
        event = "OpenMorningSubstackFeed",
        title = _("Morning Substack Feed"),
        general = true,
    })
end

function MorningSubstackFeed:onOpenMorningSubstackFeed()
    self:openFeedMenu()
    return true
end

function MorningSubstackFeed:isReadingFeedArticle()
    local doc_file = self.ui and self.ui.document and self.ui.document.file
    return type(doc_file) == "string" and doc_file:find("Morning Substack Feed", 1, true) ~= nil
end

function MorningSubstackFeed:getDownloadDir()
    local custom = self.settings:readSetting("download_dir")
    if custom and custom ~= "" then return custom end
    if lfs.attributes("/mnt/us/documents", "mode") == "directory" then
        return "/mnt/us/documents/Morning Substack Feed"
    end
    return DataStorage:getDataDir() .. "/morning_substack_feed"
end

function MorningSubstackFeed:getFeedUrl()
    return self.settings:readSetting("feed_url", DEFAULT_FEED_URL)
end

function MorningSubstackFeed:includeImages()
    return self.settings:readSetting("include_images", true)
end

function MorningSubstackFeed:ensureDir(path)
    if lfs.attributes(path, "mode") ~= "directory" then
        util.makePath(path)
    end
end

local function sanitizeFilename(name)
    local clean = tostring(name or "article")
        :gsub('[\\/:*?"<>|%c]', "")
        :gsub("%s+", " ")
        :gsub("^%s+", "")
        :gsub("%s+$", "")
    if #clean > 72 then
        clean = clean:sub(1, 72):gsub("%s+$", "")
    end
    return clean ~= "" and clean or "article"
end

function MorningSubstackFeed:getArticlePath(item)
    local lang = (item.lang or "en"):upper()
    return self.download_dir .. "/" .. sanitizeFilename(string.format("[%s] %s - %s", lang, item.source or "Feed", item.title or "Post")) .. ".epub"
end

function MorningSubstackFeed:loadLocalFeed()
    local rj = getRapidJson()
    local paths = { CACHE_FILE, self.plugin_dir .. "/initial_feed.json" }
    for _, p in ipairs(paths) do
        local f = io.open(p, "r")
        if f then
            local content = f:read("*a")
            f:close()
            if content and #content > 10 then
                local ok, data = pcall(rj.decode, content)
                if ok and type(data) == "table" and type(data.items) == "table" and #data.items > 0 then
                    stripNulls(data)
                    self.feed = data
                    return true
                end
            end
        end
    end
    return false
end

function MorningSubstackFeed:addToMainMenu(menu_items)
    menu_items.morning_substack_feed = {
        text = _("Morning Substack Feed"),
        sorting_hint = "tools",
        callback = function()
            self:openFeedMenu()
        end,
    }
    if self:isReadingFeedArticle() then
        menu_items.msf_back_to_feed = {
            text = _("← Volver a Morning Substack Feed"),
            sorting_hint = "main",
            callback = function()
                self:openFeedMenu()
            end,
        }
    end
end

function MorningSubstackFeed:getMenuTitle()
    if self.feed and self.feed.items and #self.feed.items > 0 then
        local batch_size = tonumber(self.feed.batch_size) or 5
        local total_batches = math.max(1, math.ceil(#self.feed.items / batch_size))
        return string.format("Morning Substack Feed (%d/%d)", (self.batch_index % total_batches) + 1, total_batches)
    end
    return "Morning Substack Feed"
end

function MorningSubstackFeed:openFeedMenu()
    if not self.feed then
        self:loadLocalFeed()
    end
    local items = self:buildMenuItems()
    local title = self:getMenuTitle()

    -- Reuse existing Menu widget in place to avoid widget recreation & flicker
    if self.menu and self.menu.switchItemTable then
        self.menu:switchItemTable(title, items)
        return
    end

    local Menu = require("ui/widget/menu")
    self.menu = Menu:new{
        title = title,
        item_table = items,
        is_borderless = true,
        is_popout = false,
        title_bar_fm_style = true,
        single_line = false,
        multilines_show_more_text = true,
        items_per_page = 9,
        close_callback = function()
            self.menu = nil
        end,
    }
    UIManager:show(self.menu)
end

function MorningSubstackFeed:buildMenuItems()
    local table_items = {}
    if self.feed and self.feed.items and #self.feed.items > 0 then
        local all = self.feed.items
        local batch_size = tonumber(self.feed.batch_size) or 5
        local total_batches = math.max(1, math.ceil(#all / batch_size))
        local cur_batch = self.batch_index % total_batches
        local start_i = cur_batch * batch_size + 1
        local end_i = math.min(#all, start_i + batch_size - 1)

        for i = start_i, end_i do
            local item = all[i]
            local downloaded = (lfs.attributes(self:getArticlePath(item), "mode") == "file")
            local prefix = downloaded and "✓ " or (item.discovered and "✦ " or "")
            local lang = (item.lang or "en"):upper()
            local right = string.format("%s · %s", asString(item.metric) or "★", asString(item.freshness) or "")
            local read_min = asNumber(item.read_min)
            if read_min then
                right = right .. " · " .. tostring(read_min) .. "m"
            end
            table_items[#table_items + 1] = {
                text = string.format("%s[%s · %s] %s", prefix, lang, item.topic or "Lectura", item.title or "Sin título"),
                mandatory = right,
                callback = function()
                    self:showArticleDialog(item)
                end,
            }
        end

        if total_batches > 1 then
            local next_b = ((cur_batch + 1) % total_batches) + 1
            table_items[#table_items + 1] = {
                text = string.format("→  Siguiente lote de 5  (%d/%d)", next_b, total_batches),
                mandatory = "Instantáneo",
                callback = function()
                    self.batch_index = (cur_batch + 1) % total_batches
                    self.settings:saveSetting("batch_index", self.batch_index)
                    self.settings:flush()
                    self:openFeedMenu()
                end,
            }
        end
    else
        table_items[1] = {
            text = "Aún no hay feed cargado. Pulsa Actualizar.",
            callback = function()
                self:refreshFeed()
            end,
        }
    end

    table_items[#table_items + 1] = {
        text = "⟳  Actualizar feed desde GitHub",
        mandatory = self:getFeedUrl() ~= "" and "Wi-Fi" or "Configurar URL",
        callback = function()
            self:refreshFeed()
        end,
    }

    table_items[#table_items + 1] = {
        text = "⚙  Ajustes y carpeta de descargas",
        mandatory = "Img: " .. (self:includeImages() and "ON" or "OFF"),
        callback = function()
            self:showSettingsDialog()
        end,
    }

    return table_items
end

function MorningSubstackFeed:showArticleDialog(item)
    local ButtonDialog = require("ui/widget/buttondialog")
    local epub_path = self:getArticlePath(item)
    local exists = (lfs.attributes(epub_path, "mode") == "file")

    local lines = {
        string.format("[%s · %s] %s", (item.lang or "en"):upper(), item.topic or "", item.source or ""),
    }
    if item.author and item.author ~= item.source then
        lines[#lines + 1] = "Autor: " .. item.author
    end
    if item.discovered then
        lines[#lines + 1] = "✦ Descubierto por popularidad en Substack"
    end

    local stats = {}
    local metric = asString(item.metric)
    local comments = asNumber(item.comments)
    local freshness = asString(item.freshness)
    local read_min = asNumber(item.read_min)
    local summary = asString(item.summary)
    if metric then stats[#stats + 1] = metric end
    if comments and comments > 0 then stats[#stats + 1] = tostring(comments) .. " com." end
    if freshness then stats[#stats + 1] = freshness end
    if read_min then stats[#stats + 1] = "~" .. tostring(read_min) .. " min" end
    if #stats > 0 then
        lines[#lines + 1] = table.concat(stats, " · ")
    end
    if summary and summary ~= "" then
        lines[#lines + 1] = ""
        lines[#lines + 1] = summary
    end
    lines[#lines + 1] = ""
    lines[#lines + 1] = "Tip para volver: toca arriba → ☰ → Volver al Feed."

    local dialog
    local buttons = {}
    if exists then
        buttons[#buttons + 1] = {
            {
                text = _("Abrir guardado (offline)"),
                callback = function()
                    UIManager:close(dialog)
                    self:openReader(epub_path)
                end,
            },
        }
        buttons[#buttons + 1] = {
            {
                text = _("Volver a descargar"),
                callback = function()
                    UIManager:close(dialog)
                    self:downloadAndOpen(item)
                end,
            },
        }
    else
        buttons[#buttons + 1] = {
            {
                text = self:includeImages() and _("Descargar y leer (con imágenes)") or _("Descargar y leer (solo texto)"),
                callback = function()
                    UIManager:close(dialog)
                    self:downloadAndOpen(item)
                end,
            },
        }
    end
    buttons[#buttons + 1] = {
        {
            text = _("Cerrar"),
            callback = function()
                UIManager:close(dialog)
            end,
        },
    }

    dialog = ButtonDialog:new{
        title = item.title or "Artículo",
        title_align = "left",
        info_text = table.concat(lines, "\n"),
        buttons = buttons,
    }
    UIManager:show(dialog)
end

function MorningSubstackFeed:openReader(epub_path)
    if self.menu then
        UIManager:close(self.menu)
        self.menu = nil
    end
    require("apps/reader/readerui"):showReader(epub_path)
end

function MorningSubstackFeed:downloadAndOpen(item)
    local NetworkMgr = require("ui/network/manager")
    local Trapper = require("ui/trapper")
    local InfoMessage = require("ui/widget/infomessage")
    NetworkMgr:runWhenOnline(function()
        self:ensureDir(self.download_dir)
        local epub_path = self:getArticlePath(item)
        local include_imgs = self:includeImages()
        local fetcher = getFetcher()

        Trapper:wrap(function()
            local pcall_ok, ok, err = pcall(fetcher.downloadToEpub, item, epub_path, include_imgs, Trapper)
            Trapper:clear()
            if not pcall_ok then
                UIManager:show(InfoMessage:new{
                    text = "Error al bajar este artículo:\n" .. tostring(ok),
                    timeout = 6,
                })
            elseif ok and lfs.attributes(epub_path, "mode") == "file" then
                self:openReader(epub_path)
            else
                UIManager:show(InfoMessage:new{
                    text = "No se pudo bajar este artículo.\n" .. tostring(err or ""),
                    timeout = 6,
                })
            end
        end)
    end)
end

function MorningSubstackFeed:refreshFeed()
    local InfoMessage = require("ui/widget/infomessage")
    local url = self:getFeedUrl()
    if not url or url == "" then
        UIManager:show(InfoMessage:new{
            text = "Configura tu URL de GitHub en Ajustes → Cambiar URL.",
            timeout = 5,
        })
        return
    end

    local NetworkMgr = require("ui/network/manager")
    NetworkMgr:runWhenOnline(function()
        local headers = { ["Accept"] = "application/json" }
        local etag = self.settings:readSetting("feed_etag")
        if etag and etag ~= "" and self.feed then
            headers["If-None-Match"] = etag
        end

        local msg = InfoMessage:new{ text = "Actualizando feed…" }
        UIManager:show(msg)
        UIManager:forceRePaint()

        local ok, ct, body, _, resp_headers = getFetcher().fetchUrl(url, headers, 10, 20)
        UIManager:close(msg)

        if ok and ct == "not-modified" then
            UIManager:show(InfoMessage:new{
                text = "Tu feed ya está al día (sin cambios).",
                timeout = 2,
            })
            return
        end

        if not ok or not body or #body < 50 then
            UIManager:show(InfoMessage:new{
                text = "No se pudo descargar feed.json.\n" .. tostring(body or "Error de red"),
                timeout = 5,
            })
            return
        end

        local ok_j, data = pcall(getRapidJson().decode, body)
        if not ok_j or type(data) ~= "table" or type(data.items) ~= "table" or #data.items == 0 then
            UIManager:show(InfoMessage:new{
                text = "El archivo descargado no parece un feed.json válido.",
                timeout = 5,
            })
            return
        end
        stripNulls(data)

        local f = io.open(CACHE_FILE, "w")
        if f then
            f:write(body)
            f:close()
        end

        local new_etag = resp_headers and (resp_headers["etag"] or resp_headers["ETag"])
        if new_etag and new_etag ~= "" then
            self.settings:saveSetting("feed_etag", new_etag)
        end
        self.feed = data
        self.batch_index = 0
        self.settings:saveSetting("batch_index", 0)
        self.settings:flush()

        UIManager:show(InfoMessage:new{
            text = string.format("¡Listo! %d artículos curados.", #data.items),
            timeout = 2,
        })
        self:openFeedMenu()
    end)
end

function MorningSubstackFeed:showSettingsDialog()
    local ButtonDialog = require("ui/widget/buttondialog")
    local dialog
    dialog = ButtonDialog:new{
        title = "Ajustes — Morning Substack Feed",
        buttons = {
            {
                {
                    text = self:includeImages() and "Imágenes: SÍ (tocar para cambiar)" or "Imágenes: NO (tocar para cambiar)",
                    callback = function()
                        self.settings:saveSetting("include_images", not self:includeImages())
                        self.settings:flush()
                        UIManager:close(dialog)
                        self:openFeedMenu()
                    end,
                },
            },
            {
                {
                    text = _("Cambiar URL del feed (GitHub)"),
                    callback = function()
                        UIManager:close(dialog)
                        self:promptFeedUrl()
                    end,
                },
            },
            {
                {
                    text = _("Abrir carpeta de artículos guardados"),
                    callback = function()
                        UIManager:close(dialog)
                        self:openDownloadsFolder()
                    end,
                },
            },
            {
                {
                    text = _("Cerrar"),
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
end

function MorningSubstackFeed:promptFeedUrl()
    local InputDialog = require("ui/widget/inputdialog")
    local InfoMessage = require("ui/widget/infomessage")
    local input
    input = InputDialog:new{
        title = "URL de feed.json (o solo tu usuario GitHub)",
        input = self:getFeedUrl(),
        input_hint = "tu-usuario o https://raw.githubusercontent.com/...",
        buttons = {
            {
                {
                    text = _("Cancelar"),
                    callback = function()
                        UIManager:close(input)
                    end,
                },
                {
                    text = _("Guardar"),
                    is_enter_default = true,
                    callback = function()
                        local val = (input:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        if val ~= "" and not val:match("^https?://") then
                            val = string.format("https://raw.githubusercontent.com/%s/morning-substack-feed/main/docs/feed.json", val)
                        end
                        self.settings:saveSetting("feed_url", val)
                        self.settings:saveSetting("feed_etag", "")
                        self.settings:flush()
                        UIManager:close(input)
                        UIManager:show(InfoMessage:new{
                            text = "URL guardada:\n" .. val,
                            timeout = 4,
                        })
                        self:openFeedMenu()
                    end,
                },
            },
        },
    }
    UIManager:show(input)
    input:onShowKeyboard()
end

function MorningSubstackFeed:openDownloadsFolder()
    self:ensureDir(self.download_dir)
    if self.menu then
        UIManager:close(self.menu)
        self.menu = nil
    end
    local FileManager = require("apps/filemanager/filemanager")
    if FileManager.instance then
        FileManager.instance:reinit(self.download_dir)
    else
        FileManager:showFiles(self.download_dir)
    end
end

return MorningSubstackFeed
