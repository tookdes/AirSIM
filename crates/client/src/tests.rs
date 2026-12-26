use super::*;
use airsim_protocol::CallStatus;
use std::fs;
use std::os::unix::fs::PermissionsExt;

fn app() -> App {
    App::open(std::env::temp_dir().join(Uuid::new_v4().to_string()), true)
}

#[test]
fn mock_store_round_trip() {
    let app = app();
    assert!(app.snapshot()["online"].as_bool().unwrap());
    app.dial("10086").unwrap();
    let snap = app.snapshot();
    let id = snap["call"]["id"].as_str().unwrap();
    assert!(app.dial("10086").is_err());
    assert!(app.control("dtmf", id, "x", None).is_err());
    app.control("dtmf", id, "#", None).unwrap();
    app.control("mute", id, "", Some(true)).unwrap();
    app.control("hangup", id, "", None).unwrap();
    assert!(app.snapshot()["call"].is_null());
    assert!(!app.dir.join("store.json").exists());
    app.start_incoming_mock("10086");
    assert!(app.control("hangup", id, "", None).is_err());
    assert_eq!(app.snapshot()["callMuted"], false);
    assert_eq!(app.snapshot()["call"]["state"], "incoming");
}

#[test]
fn no_takeover_and_no_stale_call_after_replacement() {
    let app = app();
    let mut s = app.state.lock().unwrap();
    let update = |s: &mut State, id: &str, state: &str, android: &str| {
        app.apply_status(
            s,
            CallStatus {
                active: Some(calls::record(
                    id.into(),
                    "incoming",
                    state,
                    "123",
                    Some(android.into()),
                )),
                ..Default::default()
            },
        )
    };
    update(&mut s, "old", "incoming", "a");
    update(&mut s, "old", "active", "a");
    assert!(s.call.is_none());
    update(&mut s, "next", "ringing", "b");
    s.answered = true;
    update(&mut s, "next", "active", "b");
    assert_eq!(s.call.as_ref().unwrap().id, "next");
    update(&mut s, "next", "active", "different");
    assert!(s.call.is_none() && !s.answered);
    update(&mut s, "new", "incoming", "c");
    assert_eq!(s.call.as_ref().unwrap().id, "new");
}

#[test]
fn legacy_dial_is_bounded_and_cannot_claim_an_incoming_call() {
    let app = app();
    let mut s = app.state.lock().unwrap();
    s.call = Some(calls::record(
        "out".into(),
        "outgoing",
        "dialing",
        "123",
        None,
    ));
    s.awaiting = Some(Instant::now() + Duration::from_secs(12));
    s.answered = true;
    app.apply_status(&mut s, CallStatus::default());
    assert!(s.awaiting.is_some());
    app.apply_status(
        &mut s,
        CallStatus {
            active: Some(calls::record(
                "other".into(),
                "incoming",
                "incoming",
                "123",
                None,
            )),
            ..Default::default()
        },
    );
    assert!(!s.answered && s.awaiting.is_none());
    assert_eq!(s.call.as_ref().unwrap().id, "other");
    s.awaiting = Some(Instant::now());
    app.apply_status(&mut s, CallStatus::default());
    assert!(s.call.is_none());
}

#[test]
fn lost_poll_is_not_a_rejection() {
    let app = app();
    app.start_incoming_mock("123");
    let mut s = app.state.lock().unwrap();
    let status = CallStatus {
        active: s.call.clone(),
        ..Default::default()
    };
    app.on_control_loss(&mut s);
    assert!(s.call.is_none());
    app.apply_status(&mut s, status.clone());
    assert!(s.call.as_ref().unwrap().is_ringing());
    app.reset_call(&mut s);
    app.apply_status(&mut s, status);
    assert!(s.call.is_none());
}

#[test]
fn expired_dial_cannot_adopt_a_later_same_number_call() {
    let app = app();
    let mut s = app.state.lock().unwrap();
    s.call = Some(calls::record(
        "local".into(),
        "outgoing",
        "dialing",
        "123",
        None,
    ));
    s.awaiting = Some(Instant::now());
    s.answered = true;
    app.apply_status(
        &mut s,
        CallStatus {
            active: Some(calls::record(
                "new".into(),
                "outgoing",
                "active",
                "123",
                None,
            )),
            ..Default::default()
        },
    );
    assert!(s.call.is_none() && !s.answered && s.awaiting.is_none());
}

#[test]
fn hold_invalidates_even_an_inflight_handshake() {
    let app = app();
    app.dial("123").unwrap();
    assert!(app.unpair().is_err());
    let mut s = app.state.lock().unwrap();
    s.pcm_ready = false;
    s.pcm_attempts = 2;
    let epoch = s.epoch;
    let mut call = s.call.clone().unwrap();
    for state in ["held", "active"] {
        call.state = state.into();
        app.apply_status(
            &mut s,
            CallStatus {
                active: Some(call.clone()),
                ..Default::default()
            },
        );
    }
    assert_ne!(s.epoch, epoch);
    assert_eq!(s.pcm_attempts, 0);
    assert!(s.answered && !s.pcm_ready);
}

#[test]
fn legacy_deletions_and_ack_retention() {
    let app = app();
    let mut data = StoreData::demo();
    let mut message = data.sms.pop().unwrap();
    message.delivery_id = None;
    message.timestamp = "1700000000".into();
    data.deleted_sms = vec![
        format!(
            "{}\0{}\0{}\0incoming",
            message.sender, message.timestamp, message.content
        ),
        "delivery:deleted".into(),
    ];
    data.save(&app.dir).unwrap();
    let mut data = StoreData::load(&app.dir).unwrap();
    data.merge_sms(vec![message.clone()]);
    assert_eq!(data.sms.len(), 1);
    message.delivery_id = Some("deleted".into());
    assert_eq!(data.merge_sms(vec![message.clone()]), ["deleted"]);
    assert_eq!(data.sms.len(), 1);
    data.sms.resize(400, data.sms[0].clone());
    message.delivery_id = Some("evicted".into());
    assert!(data.merge_sms(vec![message]).is_empty());
    fs::remove_dir_all(&app.dir).unwrap();
}

#[test]
fn call_history_cannot_replace_a_different_devices_record() {
    let mut data = StoreData::demo();
    let mut other = data.recents[0].clone();
    data.pairing.as_mut().unwrap().agent_id = "another".into();
    other.state = "active".into();
    data.upsert(other.clone());
    other.state = "ended".into();
    data.upsert(other);
    assert_eq!(data.recents.len(), 2);
    assert_ne!(
        data.recents[0].source_agent_id,
        data.recents[1].source_agent_id
    );
}

#[test]
fn durable_sms_before_ack_and_mock_isolation() {
    let app = app();
    let mut data = StoreData::demo();
    let mut m = data.sms.pop().unwrap();
    m.timestamp = "1700000000".into();
    m.delivery_id = Some("dup".into());
    let mut empty = m.clone();
    empty.delivery_id = Some("empty".into());
    empty.content.clear();
    assert_eq!(
        data.merge_sms(vec![m.clone(), empty, m.clone()]),
        vec!["dup"]
    );
    data.merge_sms(vec![m.clone()]);
    assert_eq!(data.sms.len(), 2);
    data.pairing.as_mut().unwrap().agent_id = "other".into();
    data.merge_sms(vec![m]);
    assert_eq!(data.sms.len(), 3);
    data.save(&app.dir).unwrap();
    let path = app.dir.join("store.json");
    assert_eq!(
        fs::metadata(&path).unwrap().permissions().mode() & 0o777,
        0o600
    );
    let before = fs::read(&path).unwrap();
    App::open(app.dir.clone(), true).dial("123").unwrap();
    assert_eq!(before, fs::read(&path).unwrap());
    fs::write(&path, b"broken").unwrap();
    let real = App::open(app.dir.clone(), false);
    assert!(real.unpair().is_err());
    assert_eq!(fs::read(path).unwrap(), b"broken");
    fs::remove_dir_all(&app.dir).unwrap();
}
