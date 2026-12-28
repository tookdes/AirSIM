import QtQuick 2.4
import Ubuntu.Components 1.3
import "api.js" as Api
import "Translation.js" as T
import "ContactLookup.js" as Lookup

MainView {
    id: root
    objectName: "airsimRoot"
    applicationName: "com.tooktang.airsim"
    anchorToKeyboard: true
    width: units.gu(50)
    height: units.gu(90)
    backgroundColor: "#0d1318"

    property bool online: false
    property bool connecting: false
    property bool paired: false
    property bool mock: false
    property string statusText: ""
    property string errorMessage: ""
    property string deviceName: ""
    property string phoneNumber: ""
    property string host: ""
    property int controlPort: 0
    property int pcmPort: 0
    property var simSlots: []
    property string selectedDialSimId: ""
    property string dialNumber: ""
    property string composeNumber: ""
    property string composeBody: ""
    property string selectedTab: "dial"
    property var call: null
    property bool callAudioActive: false
    property bool callMuted: false
    property bool pcmReady: false
    property var recents: []
    property var conversations: []
    property var sms: []
    property var contacts: []
    property string contactsError: ""
    property var selectedContact: null
    property string conversationSender: ""
    property var appSettings: ({ language: "zh" })
    property string bootError: ""
    property bool booted: false
    property bool dumpFetched: false
    property bool dumpEnabled: false
    property bool dumped: false
    property int localeRevision: 0
    property int stateRequestSerial: 0
    property bool statePending: false
    function isCurrent(page) { return pageStack.currentPage === page }
    property string actionError: ""
    property bool dialing: false
    property bool sending: false
    property bool dialEdited: false
    property var tones: []
    property bool toneBusy: false
    function done(status, data) {
        root.actionError = status === 200 ? "" : (data && data.error ? data.error.message : "操作未确认")
        root.refreshState()
    }
    function dial(number, simAccount) {
        if (root.dialing || root.call) return
        root.dialing = true
        var clean = String(number || "").replace(/[ ()-]/g, "")
        var payload = { number: clean }
        if (simAccount && String(simAccount).length > 0) payload.simAccount = String(simAccount)
        Api.post("/dial", payload, function (status, data) {
            root.dialing = false
            root.done(status, data)
        })
    }
    function send(number, body, success, simAccount) {
        if (root.sending) return
        root.sending = true
        var payload = { number: String(number || "").replace(/[ ()-]/g, ""), body: body }
        if (simAccount && String(simAccount).length > 0) payload.simAccount = String(simAccount)
        Api.post("/sms/send", payload, function (status, data) {
            root.sending = false
            root.done(status, data)
            if (status === 200) success()
        })
    }
    function findSimSlot(simId) {
        if (!simId || !root.simSlots) return null
        for (var i = 0; i < root.simSlots.length; i++) {
            if (root.simSlots[i].id === simId) return root.simSlots[i]
        }
        return null
    }
    function simDisplayName(simId) {
        var slot = root.findSimSlot(simId)
        return slot ? (slot.displayName || slot.shortLabel || slot.label || "SIM")
                    : T.tr(root, "默认 SIM 卡")
    }
    function nextSimId(currentId) {
        var slots = root.simSlots || []
        if (!slots.length) return ""
        if (!currentId) return slots[0].id
        for (var i = 0; i < slots.length; i++) {
            if (slots[i].id === currentId) {
                return (i + 1 < slots.length) ? slots[i + 1].id : ""
            }
        }
        return slots[0].id
    }
    function suggestedSimForSender(sender) {
        var items = root.conversations || []
        for (var i = 0; i < items.length; i++) {
            if (items[i].sender === sender) return items[i].suggestedSimId || ""
        }
        return ""
    }
    function control(action, value) {
        if (root.call) Api.post(action, {callId: root.call.id, value: value}, root.done)
    }
    function sendNextTone() {
        if (root.toneBusy || !root.tones.length) return
        root.toneBusy = true
        Api.post("/dtmf", root.tones.shift(), function (status, data) {
            root.toneBusy = false
            root.done(status, data)
            root.sendNextTone()
        })
    }
    property string currentPage: "tabs"

    Loader {
        id: screenKeep
        active: Qt.platform.pluginName !== "offscreen" && Qt.platform.pluginName !== "minimal"
        source: "ScreenKeep.qml"
        onLoaded: {
            if (item) item.keepOn = root.call !== null
        }
    }
    onCallChanged: {
        if (screenKeep.item) screenKeep.item.keepOn = root.call !== null
    }

    Component.onCompleted: {
        Api.root = root
        Api.configureFromArguments(Qt.application.arguments, function (ok) {
            if (!ok) root.bootError = "无法读取本地接口凭据"
        })
    }

    Rectangle {
        anchors.fill: parent
        z: -1
        color: "#0d1318"
    }

    function applyState(data) {
        if (!data) return
        root.online = !!data.online
        root.connecting = !!data.connecting
        root.paired = !!data.paired
        root.mock = !!data.mock
        root.statusText = data.status || ""
        root.errorMessage = data.error || ""
        root.deviceName = data.deviceName || ""
        root.phoneNumber = data.phoneNumber || ""
        root.host = data.host || ""
        root.controlPort = data.controlPort || 0
        root.pcmPort = data.pcmPort || 0
        if (!root.dialEdited) root.dialNumber = data.dialNumber || ""
        // Navigation and drafts belong to QML; older HTTP snapshots must not change recipients.
        if (!root.booted) {
            root.composeNumber = data.composeNumber || ""
            root.composeBody = data.composeBody || ""
            root.selectedTab = data.selectedTab || root.selectedTab
        }
        root.call = data.call || null
        root.callAudioActive = !!data.callAudioActive
        root.callMuted = !!data.callMuted
        root.pcmReady = !!data.pcmReady
        root.recents = data.recents || []
        root.conversations = data.conversations || []
        root.sms = data.sms || []
        root.simSlots = data.simSlots || []
        if (root.selectedDialSimId && !root.findSimSlot(root.selectedDialSimId)) {
            root.selectedDialSimId = ""
        }
        if (data.seq > Api.seq) Api.seq = data.seq
        if (!root.dumpFetched) {
            root.dumpFetched = true
            root.dumpEnabled = !!data.dumpTree
        }
    }

    function refreshState(cb) {
        root.statePending = true
        var token = ++root.stateRequestSerial
        Api.get("/state", function (status, data) {
            if (token !== root.stateRequestSerial) return
            root.statePending = false
            if (status === 200 && data) root.applyState(data)
            if (cb) cb(status === 200 && !!data)
        })
    }

    function showTab(name) {
        root.selectedTab = name
        Api.post("/tab", { tab: name }, function () {})
        if (root.currentPage !== "tabs") {
            root.currentPage = "tabs"
            pageStack.clear()
            pageStack.push(tabsPageComp)
        }
    }

    function showPair() {
        root.currentPage = "pair"
        pageStack.push(pairPageComp)
    }

    function showSettings() {
        root.currentPage = "settings"
        pageStack.push(settingsPageComp)
    }

    function showConversation(sender) {
        root.conversationSender = sender
        root.composeNumber = sender
        Api.post("/compose", { number: sender }, function () {})
        root.currentPage = "conversation"
        pageStack.push(conversationPageComp)
    }

    function showCompose(number) {
        root.composeNumber = number || ""
        root.composeBody = ""
        Api.post("/compose", { number: root.composeNumber, body: "" }, function () {})
        root.currentPage = "compose"
        pageStack.push(composePageComp)
    }

    function showContact(contact) {
        root.selectedContact = contact
        root.currentPage = "contact"
        pageStack.push(contactPageComp)
    }

    function contactName(number) {
        return Lookup.lookup(root.contacts, number)
    }

    function displayName(number) {
        var name = root.contactName(number)
        return name.length ? name : (number || T.tr(root, "未知号码"))
    }

    PageStack { id: pageStack; anchors.fill: parent }

    Label {
        anchors.bottom: parent.bottom
        anchors.horizontalCenter: parent.horizontalCenter
        z: 50
        width: parent.width - units.gu(2)
        horizontalAlignment: Text.AlignHCenter
        wrapMode: Text.Wrap
        color: "#ff8888"
        text: root.actionError || (root.call ? root.errorMessage : "")
        visible: text.length > 0
    }
    Timer { id: errorTimer; interval: 5000; onTriggered: root.actionError = "" }
    onActionErrorChanged: if (actionError) errorTimer.restart()

    Rectangle {
        objectName: "rootCallOverlay"
        MouseArea { anchors.fill: parent }
        anchors.fill: parent
        visible: !!(root.call)
        z: 30
        color: "#0d1318"
        readonly property bool ringing: !!root.call && root.call.direction === "incoming"
                && (root.call.state === "incoming" || root.call.state === "ringing")
        Column {
            anchors.centerIn: parent
            width: parent.width - units.gu(6)
            spacing: units.gu(2)
            Label {
                objectName: "rootCallTitle"
                width: parent.width
                horizontalAlignment: Text.AlignHCenter
                color: "#edf2f5"
                font.pixelSize: FontUtils.sizeToPixels("x-large")
                textFormat: Text.PlainText
                text: root.call ? root.displayName(root.call.number) : ""
            }
            Label {
                objectName: "rootCallState"
                width: parent.width
                horizontalAlignment: Text.AlignHCenter
                color: "#8ba0ae"
                text: parent.parent.ringing ? T.tr(root, "来电")
                      : (root.pcmReady ? T.tr(root, "语音链路已连接")
                                       : T.tr(root, "正在建立语音链路"))
            }
            Row {
                anchors.horizontalCenter: parent.horizontalCenter
                spacing: units.gu(2)
                visible: parent.parent.ringing
                AbstractButton {
                    objectName: "rootAnswerButton"
                    width: units.gu(12)
                    height: units.gu(6)
                    onClicked: root.control("/answer")
                    Rectangle {
                        anchors.fill: parent
                        radius: height / 2
                        color: "#3ddc84"
                        Label { anchors.centerIn: parent; text: T.tr(root, "接听"); color: "#0d1318" }
                    }
                }
                AbstractButton {
                    objectName: "rootRejectButton"
                    width: units.gu(12)
                    height: units.gu(6)
                    onClicked: root.control("/reject")
                    Rectangle {
                        anchors.fill: parent
                        radius: height / 2
                        color: "#e24b4a"
                        Label { anchors.centerIn: parent; text: T.tr(root, "拒接"); color: "#ffffff" }
                    }
                }
            }
            Grid {
                anchors.horizontalCenter: parent.horizontalCenter
                columns: 3
                columnSpacing: units.gu(1)
                rowSpacing: units.gu(1)
                visible: !!root.call && root.call.state === "active"
                Repeater {
                    model: ["1","2","3","4","5","6","7","8","9","*","0","#"]
                    AbstractButton {
                        objectName: "rootDtmf" + modelData
                        width: units.gu(8)
                        height: units.gu(5)
                        id: toneKey
                        onClicked: {
                            if (!root.call) return
                            root.tones.push({callId: root.call.id, digit: modelData})
                            root.sendNextTone()
                        }
                        Rectangle {
                            anchors.fill: parent
                            radius: units.gu(1)
                            color: toneKey.pressed ? "#22768a" : "#151f27"
                            Label {
                                anchors.centerIn: parent
                                text: modelData
                                color: "#edf2f5"
                            }
                        }
                    }
                }
            }
            Row {
                anchors.horizontalCenter: parent.horizontalCenter
                spacing: units.gu(2)
                visible: !parent.parent.ringing
                AbstractButton {
                    objectName: "rootMuteButton"
                    width: units.gu(12)
                    height: units.gu(6)
                    onClicked: root.control("/mute", !root.callMuted)
                    Rectangle {
                        anchors.fill: parent
                        radius: height / 2
                        color: "#233340"
                        Label {
                            anchors.centerIn: parent
                            text: root.callMuted ? T.tr(root, "取消静音") : T.tr(root, "静音")
                            color: "#edf2f5"
                        }
                    }
                }
                AbstractButton {
                    objectName: "rootHangupButton"
                    width: units.gu(12)
                    height: units.gu(6)
                    onClicked: root.control("/hangup")
                    Rectangle {
                        anchors.fill: parent
                        radius: height / 2
                        color: "#e24b4a"
                        Label { anchors.centerIn: parent; text: T.tr(root, "挂断"); color: "#ffffff" }
                    }
                }
            }
        }
    }

    Item {
        objectName: "bootOverlay"
        anchors.fill: parent
        visible: !root.booted
        z: 10
        ActivityIndicator {
            anchors.centerIn: parent
            running: visible && root.bootError.length === 0
        }
        Label {
            anchors.centerIn: parent
            width: parent.width - units.gu(4)
            wrapMode: Text.WordWrap
            horizontalAlignment: Text.AlignHCenter
            visible: root.bootError.length > 0
            text: root.bootError
            color: "#edf2f5"
        }
    }

    ContactsEngine {
        id: contactsEngine
        appRoot: root
    }
    onBootedChanged: if (root.booted) contactsEngine.maybeSeed()
    onMockChanged: contactsEngine.maybeSeed()

    Component { id: tabsPageComp; TabsPage { appRoot: root } }
    Component { id: pairPageComp; PairPage { appRoot: root } }
    Component { id: settingsPageComp; SettingsPage { appRoot: root } }
    Component { id: conversationPageComp; ConversationPage { appRoot: root } }
    Component { id: composePageComp; ComposePage { appRoot: root } }
    Component { id: contactPageComp; ContactDetailPage { appRoot: root } }

    Timer {
        id: bootTimer
        interval: 300
        running: true
        repeat: true
        triggeredOnStart: true
        property int attempts: 0
        onTriggered: {
            attempts++
            if (attempts > 50 && !root.booted && root.bootError.length === 0) {
                root.bootError = "启动超时：无法连接本地服务"
            }
            Api.probeOnce(function (ok) {
                if (!ok || root.statePending) return
                root.refreshState(function (stateOk) {
                    if (!root.booted && stateOk) {
                        root.booted = true
                        root.bootError = ""
                        bootTimer.stop()
                        pageStack.clear()
                        pageStack.push(tabsPageComp)
                        Api.post("/ui/ready", {}, function () {})
                        pollTimer.restart()
                        dumpTimer.restart()
                        smokeTimer.restart()
                    }
                })
            })
        }
    }

    Timer {
        id: pollTimer
        interval: 800
        repeat: true
        running: false
        onTriggered: if (!root.statePending) root.refreshState()
    }

    Timer {
        id: dumpTimer
        interval: 1000
        repeat: true
        running: true
        onTriggered: {
            if (root.dumped) return
            if (!root.booted || !root.dumpEnabled) return
            root.dumped = true
            Api.dumpTree(root)
            Api.post("/ui/dump", { lines: ["DUMP_COMPLETE"] }, function () {})
        }
    }

    Timer {
        id: smokeTimer
        interval: 1400
        repeat: false
        running: false
        onTriggered: {
            if (!root.dumpEnabled) return
            console.log("[smoke-walk] recents")
            root.showTab("recents")
            walkTimer.restart()
        }
    }
    Timer {
        id: walkTimer
        interval: 500
        repeat: true
        running: false
        property int step: 0
        onTriggered: {
            step++
            if (step === 1) {
                console.log("[smoke-walk] messages")
                root.showTab("messages")
            } else if (step === 2) {
                console.log("[smoke-walk] contacts")
                root.showTab("contacts")
            } else if (step === 3) {
                console.log("[smoke-walk] settings")
                root.showSettings()
            } else if (step === 4) {
                console.log("[smoke-walk] pair")
                root.showPair()
            } else if (step === 5) {
                console.log("[smoke-walk] compose")
                root.showCompose("10086")
            } else if (step === 6) {
                console.log("[smoke-walk] incoming")
                Api.post("/mock/incoming", { number: "10086" }, function () {
                    root.refreshState()
                })
            } else {
                stop()
                Api.dumpTree(root)
                Api.post("/ui/dump", { lines: ["WALK_COMPLETE"] }, function () {})
            }
        }
    }
}
