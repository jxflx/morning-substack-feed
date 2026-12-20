-- Morning Substack Feed plugin for KOReader
-- Shows 5 balanced, curated morning reads (AI/Tech/UI + Creative Process/Design/Marketing/Sales)
-- in English and Spanish, fetched from a lightweight GitHub Actions JSON feed.

local ArticleFetcher = require("article_fetcher")
local ButtonDialog = require("ui/widget/buttondialog")
local DataStorage = require("datastorage")
local Dispatcher = require("dispatcher")
local FFIUtil = require("ffi/util")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local LuaSettings = require("luasettings")
local Menu = require("ui/widget/menu")
local NetworkMgr = require("ui/network/manager")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local rapidjson = require("rapidjson")
local util = require("util")
local _ = require("gettext")

local DEFAULT_FEED_URL = "https://raw.githubusercontent.com/jxflx/morning-substack-feed/main/docs/feed.json"
local SETTINGS_FILE = DataStorage:getSettingsDir() .. "/morning_substack_feed.lua"
local CACHE_FILE = DataStorage:getDataDir() .. "/morning_substack_feed_cache.json"

local function stripNulls(t)
    if type(t) ~= "table" then return t end
    for k, v in pairs(t) do
        if v == rapidjson.null or type(v) == "userdata" then
            t[k] = nil
        elseif type(v) == "table" then
            stripNulls(v)
        end
    end
    return t
end

local function asNumber(v)
    return type(v) == "number" and v or nil
end

local function asString(v)
    return type(v) == "string" and v or nil
end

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
    local candidates = {
        "/mnt/us/documents/Morning Substack Feed",
        DataStorage:getDataDir() .. "/morning_substack_feed",
    }
    if lfs.attributes("/mnt/us/documents", "mode") == "directory" then
        return candidates[1]
    end
    return candidates[2]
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

function MorningSubstackFeed:sanitizeFilename(name)
    local clean = tostring(name or "article")
        :gsub("[\\/:*?\"<>|%c]", "")
        :gsub("%s+", " ")
        :gsub("^%s+", "")
        :gsub("%s+$", "")
    if #clean > 72 then
        clean = clean:sub(1, 72):gsub("%s+$", "")
    end
    if clean == "" then clean = "article" end
    return clean
end

function MorningSubstackFeed:getArticlePath(item)
    local lang = (item.lang or "en"):upper()
    local fname = self:sanitizeFilename(string.format("[%s] %s - %s", lang, item.source or "Feed", item.title or "Post"))
    return self.download_dir .. "/" .. fname .. ".epub"
end

function MorningSubstackFeed:loadLocalFeed()
    local paths = {
        CACHE_FILE,
        self.plugin_dir .. "/initial_feed.json",
    }
    for _, p in ipairs(paths) do
        local f = io.open(p, "r")
        if f then
            local content = f:read("*a")
            f:close()
            local ok, data = pcall(rapidjson.decode, content)
            if ok and type(data) == "table" and type(data.items) == "table" and #data.items > 0 then
                stripNulls(data)
                self.feed = data
                return true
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

function MorningSubstackFeed:openFeedMenu()
    if not self.feed then
        self:loadLocalFeed()
    end
    local items = self:buildMenuItems()
    local title = "Morning Substack Feed"
    if self.feed and self.feed.items and #self.feed.items > 0 then
        local batch_size = tonumber(self.feed.batch_size) or 5
        local total_batches = math.max(1, math.ceil(#self.feed.items / batch_size))
        local cur = (self.batch_index % total_batches) + 1
        title = string.format("Morning Substack Feed (%d/%d)", cur, total_batches)
    end

    if self.menu then
        UIManager:close(self.menu)
        self.menu = nil
    end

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
            local epub_path = self:getArticlePath(item)
            local downloaded = (lfs.attributes(epub_path, "mode") == "file")
            local prefix = downloaded and "✓ " or (item.discovered and "✦ " or "")
            local lang = (item.lang or "en"):upper()
            local topic = item.topic or "Lectura"
            local line = string.format("%s[%s · %s] %s", prefix, lang, topic, item.title or "Sin título")
            local right = string.format("%s · %s", item.metric or "★", item.freshness or "")
            if item.read_min then
                right = right .. " · " .. tostring(item.read_min) .. "m"
            end
            table.insert(table_items, {
                text = line,
                mandatory = right,
                callback = function()
                    self:showArticleDialog(item)
                end,
            })
        end

        if total_batches > 1 then
            local next_b = ((cur_batch + 1) % total_batches) + 1
            table.insert(table_items, {
                text = string.format("→  Siguiente lote de 5  (%d/%d)", next_b, total_batches),
                mandatory = "Instantáneo",
                callback = function()
                    self.batch_index = (cur_batch + 1) % total_batches
                    self.settings:saveSetting("batch_index", self.batch_index)
                    self.settings:flush()
                    self:openFeedMenu()
                end,
            })
        end
    else
        table.insert(table_items, {
            text = "Aún no hay feed cargado. Pulsa Actualizar.",
            callback = function()
                self:refreshFeed()
            end,
        })
    end

    table.insert(table_items, {
        text = "⟳  Actualizar feed desde GitHub",
        mandatory = self:getFeedUrl() ~= "" and "Wi-Fi" or "Configurar URL",
        callback = function()
            self:refreshFeed()
        end,
    })

    local img_state = self:includeImages() and "ON" or "OFF"
    table.insert(table_items, {
        text = "⚙  Ajustes y carpeta de descargas",
        mandatory = "Img: " .. img_state,
        callback = function()
            self:showSettingsDialog()
        end,
    })

    return table_items
end

function MorningSubstackFeed:showArticleDialog(item)
    local epub_path = self:getArticlePath(item)
    local exists = (lfs.attributes(epub_path, "mode") == "file")

    local lines = {
        string.format("[%s · %s] %s", (item.lang or "en"):upper(), item.topic or "", item.source or ""),
    }
    if item.author and item.author ~= item.source then
        table.insert(lines, "Autor: " .. item.author)
    end
    if item.discovered then
        table.insert(lines, "✦ Descubierto por popularidad en Substack")
    end
    local stats = {}
    local metric = asString(item.metric)
    local comments = asNumber(item.comments)
    local freshness = asString(item.freshness)
    local read_min = asNumber(item.read_min)
    local summary = asString(item.summary)
    if metric then table.insert(stats, metric) end
    if comments and comments > 0 then table.insert(stats, tostring(comments) .. " com.") end
    if freshness then table.insert(stats, freshness) end
    if read_min then table.insert(stats, "~" .. tostring(read_min) .. " min") end
    if #stats > 0 then
        table.insert(lines, table.concat(stats, " · "))
    end
    if summary and summary ~= "" then
        table.insert(lines, "")
        table.insert(lines, summary)
    end
    table.insert(lines, "")
    table.insert(lines, "Tip para volver: toca arriba → ☰ → Volver al Feed.")

    local dialog
    local buttons = {}
    if exists then
        table.insert(buttons, {
            {
                text = _("Abrir guardado (offline)"),
                callback = function()
                    UIManager:close(dialog)
                    self:openReader(epub_path)
                end,
            },
        })
        table.insert(buttons, {
            {
                text = _("Volver a descargar"),
                callback = function()
                    UIManager:close(dialog)
                    self:downloadAndOpen(item)
                end,
            },
        })
    else
        table.insert(buttons, {
            {
                text = self:includeImages() and _("Descargar y leer (con imágenes)") or _("Descargar y leer (solo texto)"),
                callback = function()
                    UIManager:close(dialog)
                    self:downloadAndOpen(item)
                end,
            },
        })
    end
    table.insert(buttons, {
        {
            text = _("Cerrar"),
            callback = function()
                UIManager:close(dialog)
            end,
        },
    })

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
    local ReaderUI = require("apps/reader/readerui")
    ReaderUI:showReader(epub_path)
end

function MorningSubstackFeed:downloadAndOpen(item)
    NetworkMgr:runWhenOnline(function()
        self:ensureDir(self.download_dir)
        local epub_path = self:getArticlePath(item)
        local include_imgs = self:includeImages()

        Trapper:wrap(function()
            local pcall_ok, ok, err = pcall(ArticleFetcher.downloadToEpub, item, epub_path, include_imgs, Trapper)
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
    local url = self:getFeedUrl()
    if not url or url == "" then
        UIManager:show(InfoMessage:new{
            text = "Primero configura tu URL de GitHub en Ajustes → URL del feed.\n(Por ahora puedes leer el feed inicial ya cargado.)",
            timeout = 6,
        })
        return
    end

    NetworkMgr:runWhenOnline(function()
        local msg = InfoMessage:new{ text = "Actualizando Morning Substack Feed…" }
        UIManager:show(msg)
        UIManager:forceRePaint()

        local ok, _, body = ArticleFetcher.fetchUrl(url, { ["Accept"] = "application/json" }, 12, 25)
        UIManager:close(msg)

        if not ok or not body or #body < 50 then
            UIManager:show(InfoMessage:new{
                text = "No se pudo descargar feed.json.\n" .. tostring(body or "Error de red"),
                timeout = 5,
            })
            return
        end

        local ok_j, data = pcall(rapidjson.decode, body)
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
        self.feed = data
        self.batch_index = 0
        self.settings:saveSetting("batch_index", 0)
        self.settings:flush()

        UIManager:show(InfoMessage:new{
            text = string.format("¡Listo! %d artículos curados cargados.", #data.items),
            timeout = 2,
        })
        self:openFeedMenu()
    end)
end

function MorningSubstackFeed:showSettingsDialog()
    local dialog
    local img_label = self:includeImages() and "Imágenes: SÍ (tocar para cambiar)" or "Imágenes: NO (tocar para cambiar)"
    dialog = ButtonDialog:new{
        title = "Ajustes — Morning Substack Feed",
        buttons = {
            {
                {
                    text = img_label,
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
