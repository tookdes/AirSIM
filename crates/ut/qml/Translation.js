.pragma library

var EN = {
    "AirSIM": "AirSIM",
    "拨号": "Keypad",
    "最近": "Recents",
    "短信": "Messages",
    "通讯录": "Contacts",
    "通讯录为空": "No contacts",
    "无法读取系统通讯录": "Could not read the system address book",
    "搜索姓名或号码": "Search name or number",
    "未知号码": "Unknown number",
    "设置": "Settings",
    "配对": "Pair",
    "配对安卓": "Pair Android",
    "解除配对": "Remove pairing",
    "安卓地址": "Android address",
    "配对端口": "Pairing port",
    "六位配对码": "Six-digit code",
    "开始配对": "Start pairing",
    "刷新": "Refresh",
    "接听": "Answer",
    "拒接": "Decline",
    "挂断": "Hang up",
    "静音": "Mute",
    "取消静音": "Unmute",
    "发送": "Send",
    "撰写短信": "New message",
    "号码": "Number",
    "短信内容": "Message",
    "默认 SIM 卡": "Default SIM",
    "拨号卡": "Call SIM",
    "发送线路": "Reply line",
    "尚未配对": "Not paired",
    "正在连接…": "Connecting…",
    "离线": "Offline",
    "演示模式": "Demo mode",
    "纯本地 VoWLAN": "Local VoWLAN only",
    "锁屏来电可能收不到。请把应用加入防挂起列表。": "Lock-screen ringing is limited. Add this app to Prevent app suspension.",
    "请输入号码": "Enter a number",
    "暂无通话": "No calls yet",
    "暂无短信": "No messages yet",
    "正在通话": "On a call",
    "来电": "Incoming call",
    "语音链路已连接": "Voice link connected",
    "正在建立语音链路": "Connecting voice",
    "后台接听需在 Tweak Tool 中防止应用挂起。": "Background ringing needs Prevent app suspension in Tweak Tool."
}

function tr(root, key) {
    var lang = "zh"
    if (root && root.appSettings && root.appSettings.language)
        lang = root.appSettings.language
    if (lang === "en" && EN[key])
        return EN[key]
    return key
}
