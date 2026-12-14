/**
 * Salt City Coffee — Market Events Gmail bridge
 *
 * Runs inside the events contact's Google account (jacob@saltcitycoffee.com) as a Google Apps Script.
 * Every 5 minutes it:
 *   1. sends the emails the Market Events desk has queued (quotes, confirmations, reminders, surveys,
 *      new-request alerts), from this Gmail, replying in the same thread when there is one;
 *   2. copies replies from clients (and anything sent to them from this Gmail by hand) into each
 *      event's conversation in the desk.
 *
 * SETUP (about 5 minutes, once):
 *   1. Signed in as jacob@saltcitycoffee.com, go to https://script.google.com and click New project.
 *      Name it "Market Events Gmail bridge". Replace everything in Code.gs with this file.
 *   2. Project Settings (gear) > Script Properties > Add property:
 *        MK_SECRET  = the value from Supabase:  select secret from internal_job_secrets where name = 'market_events';
 *   3. Back in the editor, pick the function "install" in the toolbar and click Run.
 *      Approve the Gmail permissions Google asks for. That creates the 5-minute trigger.
 *   4. Pick "runOnce" and click Run to send anything already waiting. Check the Executions log.
 * To stop it: pick "uninstall" and Run.
 */

var SUPABASE_URL = "https://dwysvcprzvmhxrrnogqb.supabase.co";
var SUPABASE_KEY = "sb_publishable_Xg_k2Kqg-I5NHDT4Ff7X1g_EYCQxUON";   // public key; the RPCs check MK_SECRET
var SENDER_NAME = "Salt City Coffee at the Market";

function secret_() {
  var s = PropertiesService.getScriptProperties().getProperty("MK_SECRET");
  if (!s) throw new Error("Set the MK_SECRET script property first (see SETUP at the top).");
  return s;
}

function rpc_(fn, args) {
  var r = UrlFetchApp.fetch(SUPABASE_URL + "/rest/v1/rpc/" + fn, {
    method: "post", contentType: "application/json", muteHttpExceptions: true,
    headers: { apikey: SUPABASE_KEY, Authorization: "Bearer " + SUPABASE_KEY },
    payload: JSON.stringify(args)
  });
  var code = r.getResponseCode(), text = r.getContentText();
  if (code >= 300) throw new Error(fn + " failed (" + code + "): " + text.slice(0, 300));
  return text ? JSON.parse(text) : null;
}

function install() {
  uninstall();
  ScriptApp.newTrigger("runOnce").timeBased().everyMinutes(5).create();
  Logger.log("Installed: runs every 5 minutes.");
}
function uninstall() {
  ScriptApp.getProjectTriggers().forEach(function (t) { if (t.getHandlerFunction() === "runOnce") ScriptApp.deleteTrigger(t); });
}

function runOnce() {
  var lock = LockService.getScriptLock();
  if (!lock.tryLock(10000)) return;
  try { sendQueued_(); } catch (e) { Logger.log("Send: " + e); }
  try { syncReplies_(); } catch (e) { Logger.log("Sync: " + e); }
  finally { lock.releaseLock(); }
}

// 1. outbox ---------------------------------------------------------------
function sendQueued_() {
  var s = secret_();
  var out = rpc_("mk_mail_outbox", { p_secret: s }) || [];
  out.forEach(function (m) {
    try {
      if (!m.to) throw new Error("No recipient");
      var opts = { name: SENDER_NAME };
      if (m.html) opts.htmlBody = m.html;
      var threadId = null, msgId = null, thread = null;
      if (m.thread_id) { try { thread = GmailApp.getThreadById(m.thread_id); } catch (e) { thread = null; } }
      if (thread) {
        var last = thread.getMessages().pop();
        last.reply(m.body || "", opts);   // keeps the conversation in one Gmail thread
        Utilities.sleep(1500);
        thread = GmailApp.getThreadById(m.thread_id);
        var mine = thread.getMessages().pop();
        threadId = thread.getId(); msgId = mine.getId();
      } else {
        var draft = GmailApp.createDraft(m.to, m.subject || "", m.body || "", opts);
        var sent = draft.send();
        threadId = sent.getThread().getId(); msgId = sent.getId();
      }
      rpc_("mk_mail_result", { p_secret: s, p_id: m.id, p_ok: true, p_thread: threadId, p_msgid: msgId, p_error: null });
    } catch (e) {
      rpc_("mk_mail_result", { p_secret: s, p_id: m.id, p_ok: false, p_thread: null, p_msgid: null, p_error: String(e) });
    }
  });
}

// 2. replies --------------------------------------------------------------
function syncReplies_() {
  var s = secret_();
  var me = Session.getActiveUser().getEmail().toLowerCase();
  var watch = rpc_("mk_mail_watch", { p_secret: s }) || [];
  watch.forEach(function (w) {
    var known = {}; (w.known || []).forEach(function (id) { known[id] = true; });
    var threads = {};
    (w.threads || []).forEach(function (id) { try { var t = GmailApp.getThreadById(id); if (t) threads[t.getId()] = t; } catch (e) {} });
    GmailApp.search("(from:" + w.email + " OR to:" + w.email + ") after:" + w.since, 0, 20).forEach(function (t) { threads[t.getId()] = t; });
    Object.keys(threads).forEach(function (tid) {
      threads[tid].getMessages().forEach(function (msg) {
        var id = msg.getId(); if (known[id]) return;
        var from = msg.getFrom(), to = msg.getTo() + "," + msg.getCc();
        var outgoing = from.toLowerCase().indexOf(me) >= 0;
        if (!outgoing && from.toLowerCase().indexOf(w.email) < 0) return;          // someone else on the thread
        if (outgoing && to.toLowerCase().indexOf(w.email) < 0) return;              // not to this client
        rpc_("mk_mail_inbound", { p_secret: s, p_inquiry: w.id, p_thread: tid, p_msgid: id, p_from: from, p_to: msg.getTo(),
          p_subject: msg.getSubject(), p_body: stripQuoted_(msg.getPlainBody()), p_at: msg.getDate().toISOString(), p_outgoing: outgoing });
        known[id] = true;
      });
    });
  });
}

// drop the quoted history under "On ... wrote:" so the desk shows just the new reply
function stripQuoted_(body) {
  var cut = String(body || "").split(/\r?\n(?:On .{5,200}wrote:|-{2,}\s*Original Message|From: .+\r?\nSent: )/)[0];
  return cut.replace(/(\r?\n>.*)+\s*$/, "").trim();
}
