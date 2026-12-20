-- Clean HTTPS fetcher & EPUB builder tailored for Substack, RSS, and HN articles
-- with fast e-ink grayscale image optimization for KOReader.

local Archiver = require("ffi/archiver")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local ltn12 = require("ltn12")
local rapidjson = require("rapidjson")
local http = require("socket.http")
local socket = require("socket")
local socket_url = require("socket.url")
local socketutil = require("socketutil")
local time = require("ui/time")
local util = require("util")

local ArticleFetcher = {}

local MAX_IMAGES = 20
local USER_AGENT = "Mozilla/5.0 (compatible; MorningSubstackFeed/1.0; +KOReader)"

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

local function escapeXml(s)
    if not s then return "" end
    local res = tostring(s)
        :gsub("&", "&amp;")
        :gsub("<", "&lt;")
        :gsub(">", "&gt;")
        :gsub('"', "&quot;")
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

function ArticleFetcher.normalizeSubstackImage(url)
    if not url then return url end
    if url:find("substackcdn.com", 1, true) then
        -- Convert WebP/AVIF auto-format to JPEG and resize to crisp 800px for e-ink
        url = url:gsub("f_auto", "f_jpg")
        url = url:gsub("f_webp", "f_jpg")
        url = url:gsub("w_1456", "w_800")
        url = url:gsub("w_2400", "w_800")
        url = url:gsub("w_2000", "w_800")
        url = url:gsub("w_1200", "w_800")
    end
    return url
end

function ArticleFetcher.fetchUrl(url, extra_headers, timeout, maxtime, max_redirects)
    timeout = timeout or 15
    maxtime = maxtime or 45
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

        local body = table.concat(sink)
        local num_code = tonumber(code)

        if num_code and (num_code == 301 or num_code == 302 or num_code == 303 or num_code == 307 or num_code == 308) then
            local loc = resp_headers and (resp_headers["location"] or resp_headers["Location"])
            if loc and loc ~= "" then
                if loc:sub(1, 2) == "//" then
                    loc = "https:" .. loc
                elseif loc:sub(1, 1) == "/" then
                    loc = socket_url.absolute(current_url, loc)
                end
                current_url = loc
            else
                return false, nil, "Redirect sin destino", current_url
            end
        elseif num_code and num_code >= 200 and num_code < 300 then
            local ct = resp_headers and (resp_headers["content-type"] or resp_headers["Content-Type"]) or ""
            return true, ct, body, current_url
        else
            return false, nil, tostring(status or code or "Error de red"), current_url
        end
    end
    return false, nil, "Demasiados redirects", current_url
end

local function detectImageType(data, content_type, url)
    if type(data) == "string" and #data >= 12 then
        if data:sub(1, 3) == "\255\216\255" then
            return "jpg", "image/jpeg"
        elseif data:sub(1, 8) == "\137PNG\r\n\26\n" then
            return "png", "image/png"
        elseif data:sub(1, 4) == "GIF8" then
            return "gif", "image/gif"
        elseif data:sub(1, 4) == "RIFF" and data:sub(9, 12) == "WEBP" then
            return "webp", "image/webp"
        elseif data:sub(1, 200):lower():find("<svg", 1, true) then
            return "svg", "image/svg+xml"
        end
    end
    local ct = (content_type or ""):lower()
    if ct:find("jpeg", 1, true) or ct:find("jpg", 1, true) then
        return "jpg", "image/jpeg"
    elseif ct:find("png", 1, true) then
        return "png", "image/png"
    elseif ct:find("gif", 1, true) then
        return "gif", "image/gif"
    elseif ct:find("svg", 1, true) then
        return "svg", "image/svg+xml"
    elseif ct:find("webp", 1, true) then
        return "webp", "image/webp"
    end
    local lower_url = (url or ""):lower():match("^([^?]*)") or ""
    if lower_url:match("%.png$") then return "png", "image/png" end
    if lower_url:match("%.gif$") then return "gif", "image/gif" end
    if lower_url:match("%.svg$") then return "svg", "image/svg+xml" end
    if lower_url:match("%.webp$") then return "webp", "image/webp" end
    return "jpg", "image/jpeg"
end

local function stripNoiseTags(html)
    html = html:gsub("<%s*[Ss][Cc][Rr][Ii][Pp][Tt][^>]*>.-</%s*[Ss][Cc][Rr][Ii][Pp][Tt]%s*>", "")
    html = html:gsub("<%s*[Ss][Tt][Yy][Ll][Ee][^>]*>.-</%s*[Ss][Tt][Yy][Ll][Ee]%s*>", "")
    html = html:gsub("<%s*[Nn][Oo][Ss][Cc][Rr][Ii][Pp][Tt][^>]*>.-</%s*[Nn][Oo][Ss][Cc][Rr][Ii][Pp][Tt]%s*>", "")
    html = html:gsub("<%s*[Ii][Ff][Rr][Aa][Mm][Ee][^>]*>.-</%s*[Ii][Ff][Rr][Aa][Mm][Ee]%s*>", "")
    html = html:gsub("<%s*[Ff][Oo][Rr][Mm][^>]*>.-</%s*[Ff][Oo][Rr][Mm]%s*>", "")
    html = html:gsub("<%s*[Nn][Aa][Vv][^>]*>.-</%s*[Nn][Aa][Vv]%s*>", "")
    html = html:gsub("<!--.-%-%->", "")
    -- Remove Substack inline "Subscribe" / button / audio widgets if present
    html = html:gsub('<div[^>]*class="[^"]*subscription%-widget[^"]*"[^>]*>.-</div>', "")
    html = html:gsub('<p[^>]*class="[^"]*button%-wrapper[^"]*"[^>]*>.-</p>', "")
    return html
end

local function buildArticleHeaderHtml(item, subtitle)
    local meta_parts = {}
    if item.lang then table.insert(meta_parts, item.lang:upper()) end
    if item.topic then table.insert(meta_parts, escapeXml(item.topic)) end
    if item.freshness then table.insert(meta_parts, escapeXml(item.freshness)) end
    if item.read_min then table.insert(meta_parts, tostring(item.read_min) .. " min") end
    if item.metric and item.metric ~= "" then table.insert(meta_parts, escapeXml(item.metric)) end
    local meta_line = table.concat(meta_parts, " · ")

    local sub_html = ""
    if subtitle and subtitle ~= "" then
        sub_html = '<p class="subtitle">' .. escapeXml(subtitle) .. "</p>\n"
    end
    local byline = escapeXml(item.author or item.source or "")
    if item.source and item.author and item.author ~= item.source then
        byline = byline .. " · " .. escapeXml(item.source)
    end
    local date_str = ""
    if item.published_at and #item.published_at >= 10 then
        date_str = " · " .. escapeXml(item.published_at:sub(1, 10))
    end

    return string.format([[
<header class="msf-header">
  <p class="msf-meta">%s</p>
  <h1 class="msf-title">%s</h1>
  %s<p class="msf-byline">%s%s</p>
</header>
]], meta_line, escapeXml(item.title), sub_html, byline, date_str)
end

local function wrapDocument(title, header_html, body_html)
    return string.format([[<?xml version="1.0" encoding="utf-8"?>
<!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.1//EN" "http://www.w3.org/TR/xhtml11/DTD/xhtml11.dtd">
<html xmlns="http://www.w3.org/1999/xhtml">
<head>
  <title>%s</title>
  <meta http-equiv="Content-Type" content="text/html; charset=utf-8"/>
  <link rel="stylesheet" type="text/css" href="stylesheet.css"/>
</head>
<body>
%s
<div class="msf-body">
%s
</div>
</body>
</html>]], escapeXml(title), header_html, body_html)
end

local function extractMainHtml(raw_html)
    local ok_cre, cre = pcall(require, "libs/libkoreader-cre")
    if ok_cre and cre and cre.getBalancedHTML then
        local ok_bal, balanced = pcall(cre.getBalancedHTML, raw_html, 0x0)
        if ok_bal and type(balanced) == "string" and #balanced > 0 then
            raw_html = balanced
        end
    end

    local ok_hp, htmlparser = pcall(require, "htmlparser")
    if ok_hp and htmlparser then
        local ok_p, root = pcall(htmlparser.parse, raw_html, 5000)
        if ok_p and root then
            local selectors = {
                "div.available-content",
                "div.body.markup",
                "article",
                "main",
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

    local body = raw_html:match("<[Bb][Oo][Dd][Yy][^>]*>(.*)</[Bb][Oo][Dd][Yy]>")
    return body or raw_html
end

function ArticleFetcher.fetchArticleContent(item)
    -- Fast path for Substack: official public post JSON returns clean body_html with zero clutter
    if item.source_type == "substack" and item.substack_base and item.substack_slug then
        local api_url = item.substack_base:gsub("/$", "") .. "/api/v1/posts/" .. item.substack_slug
        local ok, _, body = ArticleFetcher.fetchUrl(api_url, { ["Accept"] = "application/json" }, 15, 45)
        if ok and body and #body > 100 then
            local ok_j, data = pcall(rapidjson.decode, body)
            if ok_j and type(data) == "table" then
                stripNulls(data)
            end
            if ok_j and type(data) == "table" and type(data.body_html) == "string" and #data.body_html > 200 then
                local subtitle = data.subtitle or item.summary
                local header = buildArticleHeaderHtml(item, subtitle)
                local cleaned = stripNoiseTags(data.body_html)
                -- Prepend cover image if not already present inside body_html
                if type(data.cover_image) == "string" and data.cover_image ~= "" and not cleaned:find(data.cover_image:sub(-24), 1, true) then
                    cleaned = '<figure><img src="' .. escapeXml(data.cover_image) .. '" alt=""/></figure>\n' .. cleaned
                end
                return true, cleaned, header, item.substack_base
            end
        end
    end

    -- Generic HTML fallback for RSS, Hacker News, or non-JSON Substack pages
    local ok, _, raw_html, final_url = ArticleFetcher.fetchUrl(item.url, { ["Accept"] = "text/html,*/*" }, 15, 45)
    if not ok or not raw_html or #raw_html < 100 then
        return false, nil, nil, final_url or item.url
    end
    local cleaned_raw = stripNoiseTags(raw_html)
    local main_html = extractMainHtml(cleaned_raw)
    local header = buildArticleHeaderHtml(item, item.summary)
    return true, main_html, header, final_url or item.url
end

local STYLESHEET = [[
body {
  font-family: serif;
  line-height: 1.5;
  margin: 0;
  padding: 0;
}
.msf-header {
  border-bottom: 1.5px solid #222;
  padding-bottom: 0.7em;
  margin-bottom: 1.1em;
}
.msf-meta {
  font-family: sans-serif;
  font-size: 0.75em;
  letter-spacing: 0.05em;
  text-transform: uppercase;
  color: #444;
  margin: 0 0 0.4em 0;
}
.msf-title {
  font-size: 1.55em;
  line-height: 1.2;
  margin: 0.1em 0 0.35em 0;
}
.subtitle {
  font-style: italic;
  font-size: 1.02em;
  color: #333;
  margin: 0 0 0.5em 0;
}
.msf-byline {
  font-family: sans-serif;
  font-size: 0.8em;
  color: #444;
  margin: 0;
}
img {
  max-width: 100%;
  height: auto;
  display: block;
  margin: 0.8em auto;
}
figure {
  margin: 1em 0;
  text-align: center;
}
figcaption {
  font-size: 0.82em;
  font-style: italic;
  color: #444;
  margin-top: 0.25em;
}
blockquote {
  border-left: 3px solid #666;
  margin: 0.9em 0;
  padding: 0.1em 0 0.1em 0.9em;
  font-style: italic;
}
pre, code {
  font-family: monospace;
  font-size: 0.88em;
}
]]

local function extractImgSrc(tag)
    local src = tag:match('data%-src="([^"]+)"')
        or tag:match("data%-src='([^']+)'")
        or tag:match('data%-lazy%-src="([^"]+)"')
        or tag:match('src="([^"]+)"')
        or tag:match("src='([^']+)'")
    return src
end

function ArticleFetcher.downloadToEpub(item, epub_path, include_images, UI)
    if UI then UI:info("Descargando artículo:\n" .. (item.title or "")) end
    local ok, body_html, header_html, base_url = ArticleFetcher.fetchArticleContent(item)
    if not ok then
        return false, "No se pudo descargar el artículo."
    end

    local images = {}
    local seen_src = {}
    local img_index = 0

    if include_images then
        local candidates = {}
        local replaced_html = body_html:gsub("(<%s*[Ii][Mm][Gg][^>]*>)", function(tag)
            local raw_src = extractImgSrc(tag)
            if not raw_src or raw_src == "" or raw_src:sub(1, 5) == "data:" then
                return ""
            end
            raw_src = raw_src:gsub("&amp;", "&")
            -- Skip tiny tracking pixels
            local w = tonumber(tag:match('width="(%d+)"'))
            local h = tonumber(tag:match('height="(%d+)"'))
            if (w and w > 0 and w < 24) or (h and h > 0 and h < 24) then
                return ""
            end
            local abs_src = raw_src
            if abs_src:sub(1, 2) == "//" then
                abs_src = "https:" .. abs_src
            elseif abs_src:sub(1, 1) == "/" then
                abs_src = socket_url.absolute(base_url, abs_src)
            elseif not abs_src:match("^https?://") then
                abs_src = socket_url.absolute(base_url, abs_src)
            end
            abs_src = ArticleFetcher.normalizeSubstackImage(abs_src)

            if seen_src[abs_src] then
                return string.format('<img src="__MSF_IMG_%d__" alt=""/>', seen_src[abs_src])
            end
            if img_index >= MAX_IMAGES then
                return ""
            end
            img_index = img_index + 1
            seen_src[abs_src] = img_index
            table.insert(candidates, { idx = img_index, src = abs_src })
            return string.format('<img src="__MSF_IMG_%d__" alt=""/>', img_index)
        end)

        -- Download images gracefully; never abort whole article if one image fails
        local total = #candidates
        local last_update = time.now()
        for i, cand in ipairs(candidates) do
            if UI and (i == 1 or time.to_ms(time.since(last_update)) > 700) then
                last_update = time.now()
                local go_on = UI:info(string.format("Descargando imagen %d / %d…\n%s", i, total, item.title or ""), i >= 2)
                if go_on == false then
                    break
                end
            end
            local img_ok, ct, data = ArticleFetcher.fetchUrl(cand.src, { ["Accept"] = "image/*" }, 12, 25)
            if img_ok and data and #data > 500 then
                local ext, mimetype = detectImageType(data, ct, cand.src)
                local imgpath = string.format("images/img%03d.%s", cand.idx, ext)
                images[cand.idx] = {
                    id = string.format("img%03d", cand.idx),
                    path = imgpath,
                    mimetype = mimetype,
                    data = data,
                }
                replaced_html = replaced_html:gsub("__MSF_IMG_" .. cand.idx .. "__", imgpath)
            else
                -- Remove broken image tag cleanly
                replaced_html = replaced_html:gsub('<img src="__MSF_IMG_' .. cand.idx .. '__" alt=""/>', "")
                logger.dbg("MSF: skipped image", cand.src)
            end
        end
        body_html = replaced_html
    else
        body_html = body_html:gsub("<%s*[Ii][Mm][Gg][^>]*>", "")
    end

    -- Balance final XHTML using crengine so KOReader renders cleanly
    local full_doc = wrapDocument(item.title, header_html, body_html)
    local ok_cre, cre = pcall(require, "libs/libkoreader-cre")
    if ok_cre and cre and cre.getBalancedHTML then
        local ok_bal, balanced = pcall(cre.getBalancedHTML, full_doc, 0x0)
        if ok_bal and type(balanced) == "string" and #balanced > 0 then
            -- Ensure stylesheet link & XML header stay intact
            if not balanced:find("stylesheet.css", 1, true) then
                balanced = balanced:gsub("</head>", '<link rel="stylesheet" type="text/css" href="stylesheet.css"/></head>', 1)
            end
            full_doc = balanced
        end
    end

    if UI then UI:info("Armando EPUB…") end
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
    local ordered_imgs = {}
    for idx = 1, img_index do
        if images[idx] then
            table.insert(ordered_imgs, images[idx])
        end
    end
    for i, img in ipairs(ordered_imgs) do
        table.insert(manifest_items, string.format('    <item id="%s" href="%s" media-type="%s"/>', img.id, img.path, img.mimetype))
        if i == 1 then
            cover_meta = string.format('    <meta name="cover" content="%s"/>', img.id)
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

    for _, img in ipairs(ordered_imgs) do
        local no_comp = (img.mimetype ~= "image/svg+xml")
        epub:addFileFromMemory("OEBPS/" .. img.path, img.data, no_comp, mtime)
    end

    epub:close()
    os.rename(tmp_path, epub_path)
    collectgarbage()
    collectgarbage()
    return true, nil
end

return ArticleFetcher
