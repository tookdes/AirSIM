.pragma library

var baseUrl = ""
var authToken = ""
var root = null
var seq = 0
var tokenReady = false

function configureFromArguments(argv, done) {
    authToken = ""
    tokenReady = false
    baseUrl = ""
    var prefix = "--airsim-session="
    var file = ""
    for (var i = 0; argv && i < argv.length; i++) {
        var arg = String(argv[i])
        if (arg.indexOf(prefix) === 0) file = arg.substr(prefix.length)
    }
    if (!/^\/.*\/\.airsim-ui-[0-9a-f-]{36}\.json$/.test(file)) {
        if (done) done(false)
        return
    }
    // qmlscene on Ubuntu Touch uses local file URLs; never send credentials
    // to a port discovered by scanning or supplied independently of this file.
    var xhr = new XMLHttpRequest()
    xhr.onreadystatechange = function () {
        if (xhr.readyState !== XMLHttpRequest.DONE) return
        try {
            var session = JSON.parse(xhr.responseText)
            if (typeof session.port === "number" && session.port % 1 === 0 && session.port > 0 && session.port < 65536 &&
                    typeof session.token === "string" && /^[0-9a-f]{64}$/.test(session.token)) {
                baseUrl = "http://127.0.0.1:" + session.port
                authToken = session.token
                tokenReady = true
            }
        } catch (e) { tokenReady = false }
        if (done) done(tokenReady)
    }
    var url = "file://" + encodeURI(file).replace(/#/g, "%23").replace(/\?/g, "%3F")
    xhr.open("GET", url)
    xhr.send()
}

function probeOnce(done) {
    done(tokenReady)
}

function request(method, path, body, done) {
    if (!tokenReady) { done(0, null); return }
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
        if (item.objectName && item.objectName.length > 0) {
            kind = item.objectName
        }
        // Even mock mode can display system contacts or text entered by the user.
        if (kind.length > 0) lines.push(kind)
        var children = item.children || []
        for (var i = 0; i < children.length; i++) {
            walk(children[i], depth + 1)
        }
    }
    walk(rootItem, 0)
    post("/ui/dump", { lines: lines }, function () {})
}
