-- Lightweight, low-RAM HTTPS fetcher & streaming EPUB builder for KOReader.
-- Optimized for Kindle Basic 3 (single-core ARM, 512MB RAM, 600x800 e-ink):
--   * Streams images straight into the EPUB zip (peak RAM = 1 image, not 20).
--   * Rewrites Substack CDN URLs to native 600px eco JPEG (~50-65% smaller).
--   * Lazy-extracts article bodies without heavy DOM parsing unless needed.
--   * Single-pass image placeholder replacement (O(L), not O(N*L)).

local Archiver = require("ffi/archiver")
local logger = require("logger")
local rapidjson = require("rapidjson")
local http = require("socket.http")
local socket_url = require("socket.url")
local socketutil = require("socketutil")
local time = require("ui/time")
local util = require("util")

local ArticleFetcher = {}

local MAX_IMAGES = 14
local MIN_IMAGE_BYTES = 500
local USER_AGENT = "Mozilla/5.0 (compatible; MorningSubstackFeed/1.0; +KOReader)"

local STYLESHEET = [[
body{font-family:serif;line-height:1.5;margin:0;padding:0}
.msf-header{border-bottom:1.5px solid #222;padding-bottom:.7em;margin-bottom:1.1em}
.msf-meta{font-family:sans-serif;font-size:.75em;letter-spacing:.05em;text-transform:uppercase;color:#444;margin:0 0 .4em}
.msf-title{font-size:1.5em;line-height:1.2;margin:.1em 0 .35em}
.subtitle{font-style:italic;font-size:1.02em;color:#333;margin:0 0 .5em}
.msf-byline{font-family:sans-serif;font-size:.8em;color:#444;margin:0}
img{max-width:100%;height:auto;display:block;margin:.8em auto}
figure{margin:1em 0;text-align:center}
figcaption{font-size:.82em;font-style:italic;color:#444;margin-top:.25em}
blockquote{border-left:3px solid #666;margin:.9em 0;padding:.1em 0 .1em .9em;font-style:italic}
pre,code{font-family:monospace;font-size:.88em}
]]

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

local XML_MAP = { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ['"'] = "&quot;" }
local function escapeXml(s)
    if not s then return "" end
    local res = tostring(s):gsub('[&<>"]', XML_MAP)
    return res
end

local function normalizeUrl(url)
    local parsed = socket_url.parse(url)
    if parsed and parsed.path then
        parsed.path = util.urlEncode(parsed.path, "/%%$,:;=@&+!*'()")
        return socket_url.build(parsed)
    end
    return url
end

-- Exact Kindle Basic 3 width (600px) + eco JPEG cuts download bytes by ~50-65%
function ArticleFetcher.normalizeSubstackImage(url)
    if not url or not url:find("substackcdn.com", 1, true) then
        return url
    end
    local out = url
        :gsub("f_auto", "f_jpg")
        :gsub("f_webp", "f_jpg")
        :gsub("q_auto:good", "q_auto:eco")
        :gsub("q_auto:best", "q_auto:eco")
        :gsub("w_(%d+)", function(w)
            local n = tonumber(w)
            if n and n > 600 then return "w_600" end
            return "w_" .. w
        end)
    return out
end

-- Supports optional If-None-Match (ETag) so unchanged feeds return 304 (0 bytes).
function ArticleFetcher.fetchUrl(url, extra_headers, timeout, maxtime, max_redirects)
    timeout = timeout or 10
    maxtime = maxtime or 25
    max_redirects = max_redirects or 5

    local current_url = url
    for _ = 1, max_redirects + 1 do
        local req_url = normalizeUrl(current_url)
        local sink = {}
        local headers = {
            ["User-Agent"] = USER_AGENT,
            ["Accept"] = "*/*",
        }
        if extra_headers then
            for k, v in pairs(extra_headers) do
                headers[k] = v
            end
        end

        socketutil:set_timeout(timeout, maxtime)
        local _, code, resp_headers, status = http.request{
            url = req_url,
            method = "GET",
            redirect = false,
            sink = socketutil.table_sink(sink),
            headers = headers,
        }
        socketutil:reset_timeout()

        local num_code = tonumber(code)
        if num_code == 304 then
            return true, "not-modified", "", current_url, resp_headers
        elseif num_code and (num_code == 301 or num_code == 302 or num_code == 303 or num_code == 307 or num_code == 308) then
            local loc = resp_headers and (resp_headers["location"] or resp_headers["Location"])
            if loc and loc ~= "" then
                if loc:sub(1, 2) == "//" then
                    loc = "https:" .. loc
                elseif loc:sub(1, 1) == "/" then
                    loc = socket_url.absolute(current_url, loc)
                end
                current_url = loc
            else
                return false, nil, "Redirect sin destino", current_url, resp_headers
            end
        elseif num_code and num_code >= 200 and num_code < 300 then
            local ct = resp_headers and (resp_headers["content-type"] or resp_headers["Content-Type"]) or ""
            return true, ct, table.concat(sink), current_url, resp_headers
        else
            return false, nil, tostring(status or code or "Error de red"), current_url, resp_headers
        end
    end
    return false, nil, "Demasiados redirects", current_url, nil
end

local function detectImageType(data, content_type, url)
    if type(data) == "string" and #data >= 12 then
        local head4 = data:sub(1, 4)
        if data:sub(1, 3) == "\255\216\255" then
            return "jpg", "image/jpeg"
        elseif head4 == "\137PNG" then
            return "png", "image/png"
        elseif head4 == "GIF8" then
            return "gif", "image/gif"
        elseif head4 == "RIFF" and data:sub(9, 12) == "WEBP" then
            return "webp", "image/webp"
        elseif data:sub(1, 160):lower():find("<svg", 1, true) then
            return "svg", "image/svg+xml"
        end
    end
    local ct = (content_type or ""):lower()
    if ct:find("jpeg", 1, true) or ct:find("jpg", 1, true) then return "jpg", "image/jpeg" end
    if ct:find("png", 1, true) then return "png", "image/png" end
    if ct:find("gif", 1, true) then return "gif", "image/gif" end
    if ct:find("svg", 1, true) then return "svg", "image/svg+xml" end
    if ct:find("webp", 1, true) then return "webp", "image/webp" end
    local lower_url = (url or ""):lower():match("^([^?]*)") or ""
    if lower_url:match("%.png$") then return "png", "image/png" end
    if lower_url:match("%.gif$") then return "gif", "image/gif" end
    if lower_url:match("%.svg$") then return "svg", "image/svg+xml" end
    if lower_url:match("%.webp$") then return "webp", "image/webp" end
    return "jpg", "image/jpeg"
end

-- Fast noise stripping: skips regex scans when tags aren't present
local NOISE_TAGS = { "script", "style", "noscript", "iframe", "form", "nav" }
local function stripNoiseTags(html)
    local lower = html:lower()
    for _, tag in ipairs(NOISE_TAGS) do
        if lower:find("<" .. tag, 1, true) then
            local pat = "<" .. tag:gsub(".", function(c) return "[" .. c .. c:upper() .. "]" end) .. "[^>]*>.-</%s*" .. tag:gsub(".", function(c) return "[" .. c .. c:upper() .. "]" end) .. "%s*>"
            html = html:gsub(pat, "")
        end
    end
    if html:find("<!--", 1, true) then
        html = html:gsub("<!--.-%-%->", "")
    end
    if html:find("subscription-widget", 1, true) then
        html = html:gsub('<div[^>]*class="[^"]*subscription%-widget[^"]*"[^>]*>.-</div>', "")
    end
    if html:find("button-wrapper", 1, true) then
        html = html:gsub('<p[^>]*class="[^"]*button%-wrapper[^"]*"[^>]*>.-</p>', "")
    end
    return html
end

local function buildArticleHeaderHtml(item, subtitle)
    local meta = {}
    if item.lang then meta[#meta + 1] = tostring(item.lang):upper() end
    if item.topic then meta[#meta + 1] = escapeXml(item.topic) end
    if item.freshness then meta[#meta + 1] = escapeXml(item.freshness) end
    if item.read_min then meta[#meta + 1] = tostring(item.read_min) .. " min" end
    if item.metric and item.metric ~= "" then meta[#meta + 1] = escapeXml(item.metric) end

    local sub_html = (subtitle and subtitle ~= "") and ('<p class="subtitle">' .. escapeXml(subtitle) .. "</p>\n") or ""
    local byline = escapeXml(item.author or item.source or "")
    if item.source and item.author and item.author ~= item.source then
        byline = byline .. " · " .. escapeXml(item.source)
    end
    local date_str = (item.published_at and #item.published_at >= 10) and (" · " .. escapeXml(item.published_at:sub(1, 10))) or ""

    return string.format(
        '<header class="msf-header">\n  <p class="msf-meta">%s</p>\n  <h1 class="msf-title">%s</h1>\n  %s<p class="msf-byline">%s%s</p>\n</header>\n',
        table.concat(meta, " · "), escapeXml(item.title), sub_html, byline, date_str
    )
end

local function wrapDocument(title, header_html, body_html)
    return '<?xml version="1.0" encoding="utf-8"?>\n'
        .. '<!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.1//EN" "http://www.w3.org/TR/xhtml11/DTD/xhtml11.dtd">\n'
        .. '<html xmlns="http://www.w3.org/1999/xhtml">\n<head>\n  <title>'
        .. escapeXml(title)
        .. '</title>\n  <meta http-equiv="Content-Type" content="text/html; charset=utf-8"/>\n'
        .. '  <link rel="stylesheet" type="text/css" href="stylesheet.css"/>\n</head>\n<body>\n'
        .. header_html .. '<div class="msf-body">\n' .. body_html .. '\n</div>\n</body>\n</html>'
end

-- Fast O(L) <article>/<main> slice before falling back to heavy htmlparser DOM
local function extractMainHtml(raw_html)
    local art = raw_html:match("<[Aa][Rr][Tt][Ii][Cc][Ll][Ee][^>]*>(.*)</[Aa][Rr][Tt][Ii][Cc][Ll][Ee]>")
    if art and #art > 500 then
        return art
    end
    local main_el = raw_html:match("<[Mm][Aa][Ii][Nn][^>]*>(.*)</[Mm][Aa][Ii][Nn]>")
    if main_el and #main_el > 500 then
        return main_el
    end

    local ok_hp, htmlparser = pcall(require, "htmlparser")
    if ok_hp and htmlparser then
        local ok_p, root = pcall(htmlparser.parse, raw_html, 4000)
        if ok_p and root then
            local selectors = {
                "div.available-content",
                "div.body.markup",
                "div.post-content",
                "div.entry-content",
                "div.article-content",
                "#article-body",
                "#main-article",
                "#content",
                ".content",
            }
            for _, sel in ipairs(selectors) do
                local ok_s, nodes = pcall(function() return root:select(sel) end)
                if ok_s and nodes and #nodes > 0 then
                    local best = nodes[1]:getcontent()
                    if best and #best > 400 then
                        return best
                    end
                end
            end
        end
    end

    return raw_html:match("<[Bb][Oo][Dd][Yy][^>]*>(.*)</[Bb][Oo][Dd][Yy]>") or raw_html
end

function ArticleFetcher.fetchArticleContent(item)
    -- Fast path for Substack: official public JSON returns pristine body_html
    if item.source_type == "substack" and item.substack_base and item.substack_slug then
        local api_url = item.substack_base:gsub("/$", "") .. "/api/v1/posts/" .. item.substack_slug
        local ok, _, body = ArticleFetcher.fetchUrl(api_url, { ["Accept"] = "application/json" }, 10, 25)
        if ok and body and #body > 100 then
            local ok_j, data = pcall(rapidjson.decode, body)
            if ok_j and type(data) == "table" then
                stripNulls(data)
                if type(data.body_html) == "string" and #data.body_html > 200 then
                    local header = buildArticleHeaderHtml(item, data.subtitle or item.summary)
                    local cleaned = stripNoiseTags(data.body_html)
                    if type(data.cover_image) == "string" and data.cover_image ~= ""
                        and not cleaned:find(data.cover_image:sub(-24), 1, true)
                    then
                        cleaned = '<figure><img src="' .. escapeXml(data.cover_image) .. '" alt=""/></figure>\n' .. cleaned
                    end
                    return true, cleaned, header, item.substack_base
                end
            end
        end
    end

    local ok, _, raw_html, final_url = ArticleFetcher.fetchUrl(item.url, { ["Accept"] = "text/html,*/*" }, 12, 30)
    if not ok or not raw_html or #raw_html < 100 then
        return false, nil, nil, final_url or item.url
    end
    local cleaned = stripNoiseTags(raw_html)
    local main_html = extractMainHtml(cleaned)
    local header = buildArticleHeaderHtml(item, item.summary)
    return true, main_html, header, final_url or item.url
end

local function extractImgSrc(tag)
    return tag:match('data%-src="([^"]+)"')
        or tag:match("data%-src='([^']+)'")
        or tag:match('data%-lazy%-src="([^"]+)"')
        or tag:match('src="([^"]+)"')
        or tag:match("src='([^']+)'")
end

-- Streams images straight into the open EPUB zip to keep peak RAM tiny.
function ArticleFetcher.downloadToEpub(item, epub_path, include_images, UI)
    if UI then UI:info("Descargando artículo:\n" .. (item.title or "")) end
    local ok, body_html, header_html, base_url = ArticleFetcher.fetchArticleContent(item)
    if not ok then
        return false, "No se pudo descargar el artículo."
    end

    local epub = Archiver.Writer:new{}
    local tmp_path = epub_path .. ".tmp"
    if not epub:open(tmp_path, "epub") then
        return false, "No se pudo crear el archivo EPUB."
    end

    local mtime = os.time()
    epub:setZipCompression("store")
    epub:addFileFromMemory("mimetype", "application/epub+zip", mtime)
    epub:setZipCompression("deflate")
    epub:addFileFromMemory("META-INF/container.xml", [[<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>]], mtime)

    local manifest_items = {
        '    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>',
        '    <item id="content" href="content.html" media-type="application/xhtml+xml"/>',
        '    <item id="css" href="stylesheet.css" media-type="text/css"/>',
    }
    local cover_meta = ""

    if include_images then
        local candidates = {}
        local seen_src = {}
        local img_index = 0

        body_html = body_html:gsub("(<%s*[Ii][Mm][Gg][^>]*>)", function(tag)
            local raw_src = extractImgSrc(tag)
            if not raw_src or raw_src == "" or raw_src:sub(1, 5) == "data:" then
                return ""
            end
            raw_src = raw_src:gsub("&amp;", "&")
            local w = tonumber(tag:match('width="(%d+)"'))
            local h = tonumber(tag:match('height="(%d+)"'))
            if (w and w > 0 and w < 24) or (h and h > 0 and h < 24) then
                return ""
            end
            local abs_src = raw_src
            if abs_src:sub(1, 2) == "//" then
                abs_src = "https:" .. abs_src
            elseif not abs_src:match("^https?://") then
                abs_src = socket_url.absolute(base_url, abs_src)
            end
            abs_src = ArticleFetcher.normalizeSubstackImage(abs_src)

            local existing = seen_src[abs_src]
            if existing then
                return string.format('<img src="__MSF_IMG_%d__" alt=""/>', existing)
            end
            if img_index >= MAX_IMAGES then
                return ""
            end
            img_index = img_index + 1
            seen_src[abs_src] = img_index
            candidates[img_index] = abs_src
            return string.format('<img src="__MSF_IMG_%d__" alt=""/>', img_index)
        end)

        -- Stream each image directly to zip & discard buffer immediately
        local img_paths = {}
        local total = #candidates
        local last_update = time.now()
        for i = 1, total do
            if UI and (i == 1 or time.to_ms(time.since(last_update)) > 800) then
                last_update = time.now()
                local go_on = UI:info(string.format("Descargando imagen %d / %d…\n%s", i, total, item.title or ""), i >= 2)
                if go_on == false then
                    break
                end
            end
            local img_ok, ct, data = ArticleFetcher.fetchUrl(candidates[i], { ["Accept"] = "image/*" }, 8, 15)
            if img_ok and data and #data >= MIN_IMAGE_BYTES then
                local ext, mimetype = detectImageType(data, ct, candidates[i])
                local img_id = string.format("img%03d", i)
                local img_path = string.format("images/%s.%s", img_id, ext)
                local no_comp = (mimetype ~= "image/svg+xml")
                epub:addFileFromMemory("OEBPS/" .. img_path, data, no_comp, mtime)
                data = nil -- free immediately
                img_paths[tostring(i)] = img_path
                manifest_items[#manifest_items + 1] = string.format(
                    '    <item id="%s" href="%s" media-type="%s"/>', img_id, img_path, mimetype
                )
                if cover_meta == "" then
                    cover_meta = string.format('    <meta name="cover" content="%s"/>', img_id)
                end
            else
                logger.dbg("MSF: skipped image", candidates[i])
            end
        end

        -- Single O(L) pass to rewrite image placeholders & drop failed images
        body_html = body_html:gsub('<img src="__MSF_IMG_(%d+)__" alt=""/>', function(id)
            local path = img_paths[id]
            if path then
                return '<img src="' .. path .. '" alt=""/>'
            end
            return ""
        end)
    else
        body_html = body_html:gsub("<%s*[Ii][Mm][Gg][^>]*>", "")
    end

    -- Balance final XHTML once with crengine
    local full_doc = wrapDocument(item.title, header_html, body_html)
    local ok_cre, cre = pcall(require, "libs/libkoreader-cre")
    if ok_cre and cre and cre.getBalancedHTML then
        local ok_bal, balanced = pcall(cre.getBalancedHTML, full_doc, 0x0)
        if ok_bal and type(balanced) == "string" and #balanced > 0 then
            if not balanced:find("stylesheet.css", 1, true) then
                balanced = balanced:gsub("</head>", '<link rel="stylesheet" type="text/css" href="stylesheet.css"/></head>', 1)
            end
            full_doc = balanced
        end
    end

    local title_xml = escapeXml(item.title or "Artículo")
    local author_xml = escapeXml(item.author or item.source or "Morning Substack Feed")
    local uid = escapeXml(item.id or tostring(mtime))
    local lang_xml = escapeXml(item.lang or "es")

    local opf = string.format([[<?xml version='1.0' encoding='utf-8'?>
<package xmlns="http://www.idpf.org/2007/opf" xmlns:dc="http://purl.org/dc/elements/1.1/" unique-identifier="bookid" version="2.0">
  <metadata>
    <dc:identifier id="bookid">%s</dc:identifier>
    <dc:title>%s</dc:title>
    <dc:creator>%s</dc:creator>
    <dc:language>%s</dc:language>
    <dc:publisher>Morning Substack Feed</dc:publisher>
%s
  </metadata>
  <manifest>
%s
  </manifest>
  <spine toc="ncx">
    <itemref idref="content"/>
  </spine>
</package>]], uid, title_xml, author_xml, lang_xml, cover_meta, table.concat(manifest_items, "\n"))

    local ncx = string.format([[<?xml version='1.0' encoding='utf-8'?>
<!DOCTYPE ncx PUBLIC "-//NISO//DTD ncx 2005-1//EN" "http://www.daisy.org/z3986/2005/ncx-2005-1.dtd">
<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
  <head>
    <meta name="dtb:uid" content="%s"/>
    <meta name="dtb:depth" content="1"/>
    <meta name="dtb:totalPageCount" content="0"/>
    <meta name="dtb:maxPageNumber" content="0"/>
  </head>
  <docTitle><text>%s</text></docTitle>
  <navMap>
    <navPoint id="navpoint-1" playOrder="1">
      <navLabel><text>%s</text></navLabel>
      <content src="content.html"/>
    </navPoint>
  </navMap>
</ncx>]], uid, title_xml, title_xml)

    epub:addFileFromMemory("OEBPS/content.opf", opf, mtime)
    epub:addFileFromMemory("OEBPS/toc.ncx", ncx, mtime)
    epub:addFileFromMemory("OEBPS/stylesheet.css", STYLESHEET, mtime)
    epub:addFileFromMemory("OEBPS/content.html", full_doc, mtime)
    epub:close()

    os.rename(tmp_path, epub_path)
    collectgarbage("step", 200)
    return true, nil
end

return ArticleFetcher
