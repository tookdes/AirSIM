.pragma library

var baseUrl = ""
var authToken = ""
var root = null
var seq = 0
var probing = false
var tokenReady = false
var tokenError = ""

function configureFromArguments(argv, done) {
    authToken = ""
    tokenReady = false
    tokenError = ""
    if (!argv) {
        tokenReady = true
        if (done) done(true)
        return
    }
    for (var i = 0; i < argv.length; i++) {
        var arg = String(argv[i])
        var value = ""
        if (arg.indexOf("--airsim-api-port=") === 0) {
            value = arg.substr("--airsim-api-port=".length)
        } else if (arg === "--airsim-api-port" && i + 1 < argv.length) {
            value = String(argv[i + 1])
            i++
        } else if (arg.indexOf("--airsim-api-token=") === 0) {
            authToken = arg.substr("--airsim-api-token=".length)
            continue
        } else if (arg === "--airsim-api-token" && i + 1 < argv.length) {
            authToken = String(argv[i + 1])
            i++
            continue
        }
        if (value.length > 0) {
            var port = parseInt(value, 10)
            if (!isNaN(port) && port > 0 && port < 65536) {
                baseUrl = "http://127.0.0.1:" + port
            }
        }
    }
    tokenReady = true
    if (done) done(true)
}

function _candidates() {
    var ports = []
    for (var p = 48340; p <= 48355; p++) ports.push(p)
    return ports
}

function probeOnce(done) {
    if (!tokenReady) { if (done) done(false); return }
    if (baseUrl !== "") { done(true); return }
    if (probing) return
    probing = true
    var ports = _candidates()
    var tried = 0
    function finish(ok) {
        probing = false
        done(ok)
    }
    function tryNext() {
        if (tried >= ports.length) {
            finish(false)
            return
        }
        var port = ports[tried]
        tried++
        var xhr = new XMLHttpRequest()
        xhr.open("GET", "http://127.0.0.1:" + port + "/state")
        if (authToken.length > 0) {
            xhr.setRequestHeader("Authorization", "Bearer " + authToken)
        }
        xhr.onreadystatechange = function () {
            if (xhr.readyState !== XMLHttpRequest.DONE) return
            if (xhr.status === 200 && baseUrl === "") {
                baseUrl = "http://127.0.0.1:" + port
                console.log("[api] connected to", baseUrl)
                finish(true)
            } else {
                tryNext()
            }
        }
        xhr.send()
    }
    tryNext()
}

function request(method, path, body, done) {
    var xhr = new XMLHttpRequest()
    xhr.open(method, baseUrl + path)
    xhr.setRequestHeader("Content-Type", "application/json")
    if (authToken.length > 0) {
        xhr.setRequestHeader("Authorization", "Bearer " + authToken)
    }
    xhr.onreadystatechange = function () {
        if (xhr.readyState !== XMLHttpRequest.DONE) return
        var data = null
        try { data = JSON.parse(xhr.responseText) } catch (e) { data = null }
        done(xhr.status, data)
    }
    xhr.send(body === undefined || body === null ? "" : JSON.stringify(body))
}

function get(path, done) { request("GET", path, undefined, done) }
function post(path, body, done) { request("POST", path, body, done) }

function dumpTree(rootItem) {
    var lines = []
    function walk(item, depth) {
        if (!item || depth > 14) return
        if (item.visible === false) return
        var kind = ""
        var label = ""
        if (item.objectName && item.objectName.length > 0) {
            kind = item.objectName
        }
        if (typeof item.text === "string" && item.text.length > 0) {
            label = item.text
        } else if (typeof item.title === "string" && item.title.length > 0) {
            label = item.title
        } else if (typeof item.placeholderText === "string" && item.placeholderText.length > 0) {
            label = item.placeholderText
        }
        if (kind.length > 0 || label.length > 0) {
            lines.push(kind + (label.length > 0 ? " | " + label : ""))
        }
        var children = item.children || []
        for (var i = 0; i < children.length; i++) {
            walk(children[i], depth + 1)
        }
    }
    walk(rootItem, 0)
    post("/ui/dump", { lines: lines }, function () {})
}
