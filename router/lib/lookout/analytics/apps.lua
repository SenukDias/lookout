-- analytics/apps: which app a domain belongs to, and which lookups are background check-ins.
-- Public:
--   APPMAP                 { { app, { domain suffixes } } }
--   appof(domain)          app name or nil (longest suffix wins)
--   is_media(domain)       app name or nil (dedicated media/download CDN suffix)
--   has_media(app)         true when the app splits bulk media onto dedicated CDN domains
--   background(domain)     true for log / telemetry / push host names
--   SYSTEM                 apps that keep connections open in the background (never "time in apps")
local M = {}

-- apps that keep connections open in the background; they never count as time in apps
M.SYSTEM = { Apple = true, ["App Store"] = true, iCloud = true, Samsung = true, Microsoft = true, Xiaomi = true, Tuya = true,
                      TCL = true, Google = true, ["Google Play"] = true, Speedtest = true, Alexa = true, OneDrive = true, Dropbox = true,
                      ["Google Drive"] = true, Truecaller = true }
-- apps phone home while closed (Netflix pings logs.netflix.com every ~30 s); such lookups
-- shouldn't make an app look "in use"
local function background(dom)
  local h = dom:match("^([^%.]+)%.") or ""
  if h:match("^logs?$") or h:match("^telemetry") or h:match("^metrics") or h:match("^analytics") or h:match("^stats$")
     or h:match("^beacons?%d*$") or h:match("^push$") or h:match("^events?$") or h:match("^crash") or h:match("^diag") then return true end
  return dom:find("%.logs?%.") or dom:find("%.push%.") or dom:find("%.telemetry%.") or dom:find("%.metrics%.") or false
end
-- longest suffix wins, so tv.apple.com is "Apple TV" and plain apple.com is "Apple"
local APPMAP = {
  -- video and music
  { "YouTube", { "youtube.com", "googlevideo.com", "ytimg.com", "ggpht.com", "youtubei.googleapis.com", "youtube-nocookie.com", "youtu.be" } },
  { "Netflix", { "netflix.com", "netflix.net", "nflxvideo.net", "nflximg.net", "nflxso.net", "nflxext.com" } },
  { "Prime Video", { "primevideo.com", "aiv-cdn.net", "aiv-delivery.net", "pv-cdn.net" } },
  { "JioHotstar", { "hotstar.com", "hotstarext.com", "jiocinema.com", "jiohotstar.com", "jiocinema.net" } },
  { "Disney+", { "disneyplus.com", "disney-plus.net", "dssott.com", "bamgrid.com" } },
  { "SonyLIV", { "sonyliv.com" } },
  { "ZEE5", { "zee5.com" } },
  { "Apple TV", { "tv.apple.com", "hls.itunes.apple.com", "play.itunes.apple.com", "uts-api.itunes.apple.com" } },
  { "Twitch", { "twitch.tv", "ttvnw.net", "live-video.net", "jtvnw.net" } },
  { "Crunchyroll", { "crunchyroll.com" } },
  { "Vimeo", { "vimeo.com", "vimeocdn.com" } },
  { "TorBox", { "torbox.app", "tb-cdn.pw", "tb-cdn.io" } },
  { "Real-Debrid", { "real-debrid.com", "rdeb.io" } },
  { "AllDebrid", { "alldebrid.com", "alldebrid.fr" } },
  { "Premiumize", { "premiumize.me", "energycdn.com" } },
  { "Spotify", { "spotify.com", "scdn.co", "spotifycdn.com", "spotifycdn.net" } },
  { "Apple Music", { "music.apple.com", "aod.itunes.apple.com", "aod-ssl.itunes.apple.com", "audio-ssl.itunes.apple.com", "mvod.itunes.apple.com" } },
  { "JioSaavn", { "jiosaavn.com", "saavn.com", "saavncdn.com" } },
  { "SoundCloud", { "soundcloud.com", "sndcdn.com" } },
  -- social and chat
  { "Instagram", { "instagram.com", "cdninstagram.com" } },
  { "WhatsApp", { "whatsapp.net", "whatsapp.com" } },
  { "Facebook", { "facebook.com", "fbcdn.net", "facebook.net", "fb.com" } },
  { "Messenger", { "messenger.com" } },
  { "Threads", { "threads.net", "threads.com" } },
  { "X", { "twitter.com", "x.com", "twimg.com", "t.co" } },
  { "Snapchat", { "snapchat.com", "sc-cdn.net", "snap-dev.net" } },
  { "TikTok", { "tiktok.com", "tiktokcdn.com", "tiktokv.com", "tiktokcdn-us.com", "byteoversea.com" } },
  { "Telegram", { "telegram.org", "t.me" } },
  { "Signal", { "signal.org", "whispersystems.org" } },
  { "Discord", { "discord.gg", "discord.com", "discordapp.com", "discordapp.net", "discord.media" } },
  { "Reddit", { "reddit.com", "redd.it", "redditmedia.com", "redditstatic.com" } },
  { "Pinterest", { "pinterest.com", "pinimg.com" } },
  { "LinkedIn", { "linkedin.com", "licdn.com" } },
  { "Quora", { "quora.com", "quoracdn.net" } },
  { "Truecaller", { "truecaller.com" } },
  { "Wikipedia", { "wikipedia.org", "wikimedia.org" } },
  -- work and dev
  { "GitHub", { "github.com", "githubusercontent.com", "githubassets.com", "github.io" } },
  { "Claude", { "anthropic.com", "claude.ai", "claude.com", "claudeusercontent.com" } },
  { "ChatGPT", { "openai.com", "chatgpt.com", "oaistatic.com", "oaiusercontent.com" } },
  { "Gemini", { "gemini.google.com", "bard.google.com" } },
  { "Perplexity", { "perplexity.ai" } },
  { "T3 Code", { "t3.codes", "t3coderelay.com" } },
  { "Cursor", { "cursor.sh", "cursor.com", "cursorapi.com" } },
  { "VS Code", { "vscode.dev", "vscode-cdn.net", "vsassets.io", "visualstudio.com", "vscode-unpkg.net" } },
  { "npm", { "npmjs.org", "npmjs.com" } },
  { "Docker", { "docker.com", "docker.io" } },
  { "Vercel", { "vercel.com", "vercel.app" } },
  { "Slack", { "slack.com", "slack-edge.com", "slack-msgs.com", "slack-imgs.com", "slackb.com" } },
  { "Teams", { "teams.microsoft.com", "teams.live.com", "teams.cloud.microsoft" } },
  { "Outlook", { "outlook.com", "outlook.office.com", "outlook.office365.com", "outlook.live.com" } },
  { "OneDrive", { "onedrive.com", "onedrive.live.com", "1drv.com", "1drv.ms" } },
  { "Zoom", { "zoom.us", "zoom.com" } },
  { "Google Meet", { "meet.google.com" } },
  { "Gmail", { "mail.google.com", "gmail.com" } },
  { "Google Drive", { "drive.google.com", "docs.google.com", "drive.usercontent.google.com" } },
  { "Google Maps", { "maps.google.com", "maps.googleapis.com", "maps.gstatic.com" } },
  { "Google Play", { "play.google.com", "play.googleapis.com", "play-fe.googleapis.com", "play-lh.googleusercontent.com" } },
  { "Dropbox", { "dropbox.com", "dropboxapi.com", "dropboxusercontent.com" } },
  { "Notion", { "notion.so", "notion.com", "notion-static.com" } },
  { "Figma", { "figma.com" } },
  { "Linear", { "linear.app" } },
  { "Atlassian", { "atlassian.com", "atlassian.net", "jira.com" } },
  { "Grammarly", { "grammarly.com", "grammarly.io" } },
  { "Duolingo", { "duolingo.com" } },
  -- gaming
  { "Steam", { "steamcontent.com", "steampipe.akamaized.net", "steampowered.com", "steamstatic.com", "steamserver.net", "steamcommunity.com" } },
  { "PlayStation", { "playstation.net", "playstation.com", "sonyentertainmentnetwork.com" } },
  { "Xbox", { "xboxlive.com", "xbox.com" } },
  { "Epic Games", { "epicgames.com", "unrealengine.com", "epicgames.dev" } },
  { "Riot Games", { "riotgames.com", "riotcdn.net", "leagueoflegends.com", "playvalorant.com", "pvp.net" } },
  { "BGMI", { "battlegroundsmobileindia.com", "pubgmobile.com", "igamecj.com", "proximabeta.com", "krafton.com" } },
  { "Free Fire", { "freefiremobile.com", "garena.com" } },
  { "Call of Duty", { "callofduty.com", "activision.com", "demonware.net" } },
  { "Battle.net", { "battle.net", "blizzard.com" } },
  { "EA", { "ea.com", "origin.com" } },
  { "Roblox", { "roblox.com", "rbxcdn.com" } },
  { "Minecraft", { "minecraft.net", "mojang.com", "minecraftservices.com" } },
  { "Ubisoft", { "ubisoft.com", "ubi.com" } },
  { "Nintendo", { "nintendo.net", "nintendo.com" } },
  { "Supercell", { "supercell.com", "supercell.net", "clashofclans.com", "clashroyale.com", "brawlstars.com" } },
  { "GeForce NOW", { "geforcenow.com", "nvidiagrid.net", "nvidia.com" } },
  -- shopping, food, payments, rides
  { "Amazon", { "amazon.in", "amazon.com", "media-amazon.com", "ssl-images-amazon.com" } },
  { "Flipkart", { "flipkart.com", "flixcart.com" } },
  { "Myntra", { "myntra.com", "myntassets.com" } },
  { "Swiggy", { "swiggy.com", "swiggy.in" } },
  { "Zomato", { "zomato.com", "zmtcdn.com" } },
  { "Blinkit", { "blinkit.com", "grofers.com" } },
  { "Zepto", { "zeptonow.com", "zepto.com" } },
  { "PhonePe", { "phonepe.com" } },
  { "Paytm", { "paytm.com", "paytm.in" } },
  { "Google Pay", { "pay.google.com" } },
  { "Uber", { "uber.com", "ubercdn.net" } },
  { "Ola", { "olacabs.com" } },
  -- devices and platforms
  { "Apple", { "apple.com", "mzstatic.com", "apple-dns.net", "aaplimg.com", "cdn-apple.com", "itunes.apple.com" } },
  { "App Store", { "apps.apple.com", "iosapps.itunes.apple.com", "osxapps.itunes.apple.com" } },
  { "iCloud", { "icloud.com", "icloud-content.com", "apple-cloudkit.com" } },
  { "Alexa", { "alexa.amazon.com", "alexa.amazon.in", "amazonalexa.com" } },
  { "Samsung", { "samsung.com", "samsungcloud.com", "samsungapps.com", "samsungosp.com" } },
  { "Microsoft", { "microsoft.com", "windows.com", "windowsupdate.com", "live.com", "office.com", "office.net", "msftconnecttest.com", "bing.com", "msn.com", "azure.com", "skype.com", "microsoftonline.com" } },
  { "Xiaomi", { "mi.com", "xiaomi.com", "miui.com", "xiaomi.net" } },
  { "Tuya", { "tuya.com", "tuyaeu.com", "tuyain.com", "tuyaus.com", "tuyacn.com" } },
  { "TCL", { "leiniao.com", "tcllauncher.com", "cedock.com" } },
  { "Speedtest", { "speedtest.net", "ookla.com", "fast.com" } },
  { "Google", { "google.com", "gstatic.com", "googleapis.com", "gvt1.com", "gvt2.com", "googleusercontent.com", "google.co.in", "googletagmanager.com" } },
}
local SUFFIX = {}
for _, a in ipairs(APPMAP) do for _, s in ipairs(a[2]) do SUFFIX[s] = a[1] end end
local function lookup(tbl, dom)
  local d = dom
  while d do
    if tbl[d] then return tbl[d] end
    d = d:match("^[^%.]+%.(.+)$")
  end
  return nil
end
local function appof(dom) return lookup(SUFFIX, dom) end
-- apps that deliver bulk video/audio/game data from dedicated CDN domains while keeping
-- idle control/API sockets open on their main domains in the background
local MEDIA = {
  Netflix = { "nflxvideo.net" },
  YouTube = { "googlevideo.com" },
  ["Prime Video"] = { "aiv-cdn.net", "aiv-delivery.net", "pv-cdn.net" },
  ["Disney+"] = { "dssott.com" },
  ["Apple TV"] = { "hls.itunes.apple.com", "tv.apple.com" },
  Twitch = { "ttvnw.net", "live-video.net" },
  Vimeo = { "vimeocdn.com" },
  ["Apple Music"] = { "aod.itunes.apple.com", "aod-ssl.itunes.apple.com", "audio-ssl.itunes.apple.com", "mvod.itunes.apple.com" },
  Steam = { "steamcontent.com", "steampipe.akamaized.net" },
  TorBox = { "tb-cdn.pw", "tb-cdn.io" },
}
local MEDIA_SUFFIX, HAS_MEDIA = {}, {}
for app, list in pairs(MEDIA) do
  HAS_MEDIA[app] = true
  for _, s in ipairs(list) do MEDIA_SUFFIX[s] = app end
end
local function is_media(dom)
  local app = lookup(MEDIA_SUFFIX, dom)
  -- googlevideo.com carries non-video TV telemetry (e.g. eligibility-panelresearch.googlevideo.com);
  -- real YouTube video edge nodes start with r<digits> or rr<digits>
  if app == "YouTube" and not dom:match("^r+%d") then return nil end
  -- tv.apple.com hosts both UI/catalog and video edges (vod-*.tv.apple.com, hls-*.tv.apple.com)
  if app == "Apple TV" and dom:match("%.tv%.apple%.com$") and not dom:match("^vod[%-%.]") and not dom:match("^hls[%-%.]") then return nil end
  if app == "Apple TV" and dom == "tv.apple.com" then return nil end
  return app
end
local function has_media(app) return HAS_MEDIA[app] == true end
M.APPMAP, M.appof, M.background, M.is_media, M.has_media = APPMAP, appof, background, is_media, has_media

return M
