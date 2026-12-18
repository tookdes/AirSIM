.pragma library

function normalize(phone) {
    if (!phone) return ""
    var value = String(phone)
    var out = ""
    for (var i = 0; i < value.length; i++) {
        var ch = value.charAt(i)
        if ((ch >= "0" && ch <= "9") || ch === "+") out += ch
    }
    if (out.indexOf("+86") === 0) out = out.substring(3)
    else if (out.indexOf("86") === 0 && out.length > 11) out = out.substring(2)
    return out
}

function phonesFrom(contact) {
    var phones = []
    if (!contact) return phones
    if (contact.phones && contact.phones.length !== undefined
            && (contact.phones.length === 0 || typeof contact.phones[0] === "string")) {
        for (var i = 0; i < contact.phones.length; i++) {
            var n = normalize(contact.phones[i])
            if (n) phones.push(n)
        }
        return phones
    }
    var nums = contact.phoneNumbers
    if (nums) {
        for (var j = 0; j < nums.length; j++) {
            var number = nums[j] && nums[j].number ? nums[j].number : ""
            var normalized = normalize(number)
            if (normalized) phones.push(normalized)
        }
    }
    return phones
}

function nameFrom(contact) {
    if (!contact) return ""
    if (typeof contact.name === "string" && contact.name.length)
        return contact.name
    if (contact.displayLabel && contact.displayLabel.label)
        return contact.displayLabel.label
    if (contact.name) {
        var parts = []
        if (contact.name.firstName) parts.push(contact.name.firstName)
        if (contact.name.middleName) parts.push(contact.name.middleName)
        if (contact.name.lastName) parts.push(contact.name.lastName)
        if (parts.length) return parts.join(" ")
    }
    return ""
}

function snapshot(contact) {
    var phones = phonesFrom(contact)
    var name = nameFrom(contact)
    if (!name && phones.length) name = phones[0]
    return {
        id: (contact && (contact.contactId || contact.id)) || name,
        name: name,
        phones: phones
    }
}

function lookup(list, number) {
    var target = normalize(number)
    if (!target || !list) return ""
    var i, c, p
    for (i = 0; i < list.length; i++) {
        c = list[i]
        if (!c || !c.phones) continue
        for (p = 0; p < c.phones.length; p++) {
            if (c.phones[p] === target) return c.name || ""
        }
    }
    if (target.length < 7) return ""
    var suffix = target.substring(target.length - 7)
    for (i = 0; i < list.length; i++) {
        c = list[i]
        if (!c || !c.phones) continue
        for (p = 0; p < c.phones.length; p++) {
            var phone = c.phones[p]
            if (phone.length >= 7 && phone.substring(phone.length - 7) === suffix)
                return c.name || ""
        }
    }
    return ""
}

function matchesSearch(contact, term) {
    if (!contact) return false
    if (!term) return true
    var needle = String(term).toLowerCase()
    if ((contact.name || "").toLowerCase().indexOf(needle) >= 0) return true
    var digits = normalize(term)
    if (!digits) return false
    var phones = contact.phones || []
    for (var i = 0; i < phones.length; i++) {
        if (String(phones[i]).indexOf(digits) >= 0) return true
    }
    return false
}
