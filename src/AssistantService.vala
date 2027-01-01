/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Orbylis Desktop
 */

/**
 * What Orby, the desktop's assistant, may do with mail: search every folder of every account but Junk and Trash, read a
 * message or its conversation, and open a filled-in composer for the person to send from. There is nothing here that
 * sends, moves, marks or deletes. org.orbylis.mail.Assistant1 on Mail's bus name; it answers only whoever owns
 * org.orbylis.orby (a sandboxed app cannot own that name), and nobody while AI is off.
 *
 * A message is named "<account uid>|<folder>|<message uid>".
 */
[DBus (name = "org.orbylis.mail.Assistant1")]
public class Mail.AssistantService : Object {
    private const string PATH = "/org/orbylis/mail/Assistant";
    private const int MAX_RESULTS = 20;
    // How many of a search's results one sender may take before others have had their turn
    private const int PER_SENDER = 2;
    private const int MAX_PREVIEW = 200;
    private const int MAX_BODY = 6000;
    private const int MAX_THREAD = 10;
    // A search answers within this, saying when some folders were not reached
    private const int SEARCH_SECONDS = 25;
    private const int64 FRESH_FOR = 5 * TimeSpan.MINUTE;

    private class Place {
        public Backend.Account account;
        public string name;
    }

    private class Hit {
        public Camel.MessageInfo info;
        public string id;
    }

    private unowned Application app;
    private DBusConnection connection;
    private HashTable<string, int64?> refreshed = new HashTable<string, int64?> (str_hash, str_equal);

    [DBus (visible = false)]
    public void export (Application app, DBusConnection connection) {
        this.app = app;
        this.connection = connection;
        try {
            connection.register_object (PATH, this);
        } catch (IOError e) {
            warning ("Orby cannot use Mail: %s", e.message);
        }
    }

    // Starts the short timeout: a service that was never held stays ten seconds, long enough to be reported
    [DBus (visible = false)]
    public void touch () {
        app.hold ();
        app.release ();
    }

    [DBus (visible = false)]
    public void hold () {
        app.hold ();
    }

    [DBus (visible = false)]
    public void release () {
        app.release ();
    }

    private async void check (BusName sender) throws DBusError, IOError {
        var owner = "";
        app.hold ();
        try {
            var reply = yield connection.call ("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",
                "GetNameOwner", new Variant ("(s)", "org.orbylis.orby"), new VariantType ("(s)"), DBusCallFlags.NONE, 2000);
            reply.get ("(s)", out owner);
        } catch (Error e) {
            debug ("%s", e.message);
        }
        try {
            if (owner != sender) throw new DBusError.ACCESS_DENIED ("Only Orby may read mail this way.");
            yield require_ai ();
        } finally {
            app.release ();
        }
    }

    [DBus (visible = false)]
    public async void require_ai () throws DBusError {
        var gate = Marble.AiGate.get_default ();
        // Just started, the gate may still be asking the model service
        for (var i = 0; i < 20 && !gate.available; i++) {
            Timeout.add (100, require_ai.callback);
            yield;
        }
        if (!gate.available) throw new DBusError.ACCESS_DENIED ("AI is turned off.");
    }

    private async Gee.LinkedList<Backend.Account> accounts () throws IOError {
        unowned var session = Backend.Session.get_default ();
        yield session.start ();
        var all = session.get_accounts ();
        // Started just now: give the servers a moment, and go on with what is saved if they do not answer
        for (var i = 0; i < 100 && NetworkMonitor.get_default ().network_available; i++) {
            var waiting = false;
            foreach (var account in all) waiting = waiting || !account.is_connected;
            if (!waiting) break;
            Timeout.add (100, accounts.callback);
            yield;
        }
        if (all.size == 0) throw new IOError.NOT_FOUND ("No mail account is set up.");
        return all;
    }

    private static void collect (Camel.FolderInfo? first, GenericArray<string> into) {
        for (unowned Camel.FolderInfo? info = first; info != null; info = info.next) {
            var type = (int) info.flags & Camel.FOLDER_TYPE_MASK;
            if (type != Camel.FolderInfoFlags.TYPE_TRASH && type != Camel.FolderInfoFlags.TYPE_JUNK
                && !(Camel.FolderInfoFlags.VIRTUAL in info.flags) && !(Camel.FolderInfoFlags.NOSELECT in info.flags)) {
                into.add (info.full_name);
            }
            collect (info.child, into);
        }
    }

    // Read each time: the account's own list is not updated when a folder is renamed, added or removed
    private async GenericArray<string> folder_names (Backend.Account account) {
        var names = new GenericArray<string> ();
        try {
            var info = yield ((Camel.Store) account.service).get_folder_info (null,
                Camel.StoreGetFolderInfoFlags.RECURSIVE | Camel.StoreGetFolderInfoFlags.FAST, Priority.DEFAULT, null);
            collect (info, names);
        } catch (Error e) {
            debug ("%s", e.message);
            collect (account.folders, names);
        }
        return names;
    }

    private async Camel.Folder open (Backend.Account account, string name, Cancellable cancel) throws Error {
        var store = (Camel.Store) account.service;
        var folder = yield store.get_folder (name, Camel.StoreGetFolderFlags.NONE, Priority.DEFAULT, cancel);
        if (folder == null) throw new IOError.NOT_FOUND ("That folder is gone.");
        var key = account.service.uid + "|" + name;
        var before = refreshed[key];
        if (account.is_connected && (before == null || get_monotonic_time () - before > FRESH_FOR)) {
            try {
                yield folder.refresh_info (Priority.DEFAULT, cancel);
                refreshed[key] = get_monotonic_time ();
            } catch (IOError.CANCELLED e) {
                throw e;
            } catch (Error e) {
                // What is saved is still searched
                debug ("%s: %s", name, e.message);
            }
        }
        return folder;
    }

    private static async GenericArray<string> matches (Camel.Folder folder, string expression, Cancellable cancel) throws Error {
        var found = new GenericArray<string> ();
        Error? failed = null;
        SourceFunc resume = matches.callback;
        // A search may go to the server, which must not hold up the window
        new Thread<void> ("mail-search", () => {
            try {
                if (expression == "") {
                    // Held while it is read: its data does not keep the array alive
                    var all = folder.dup_uids ();
                    foreach (var uid in all.data) found.add (uid);
                } else {
                    GenericArray<weak string>? uids;
                    folder.search_sync (expression, out uids, cancel);
                    if (uids != null) {
                        foreach (var uid in uids.data) found.add (uid);
                    }
                }
            } catch (Error e) {
                failed = e;
            }
            Idle.add ((owned) resume);
        });
        yield;
        if (failed != null) throw failed;
        return found;
    }

    private static string json (Json.Node node) {
        var generator = new Json.Generator ();
        generator.root = node;
        return generator.to_data (null);
    }

    // The newest matches, except that one busy sender (a code host's notices) must not push everything else out: each
    // sender's newest few are taken first, and what is left over fills the remaining places
    private static GenericArray<Hit> pick (GenericArray<Hit> newest_first, int wanted) {
        var chosen = new GenericSet<Hit> (direct_hash, direct_equal);
        var taken = new HashTable<string, int> (str_hash, str_equal);
        var count = 0;
        for (var i = 0; i < newest_first.length && count < wanted; i++) {
            var from = newest_first[i].info.from ?? "";
            var start = from.last_index_of_char ('<');
            var sender = (start < 0 ? from : from.substring (start)).down ();
            if (taken[sender] >= PER_SENDER) continue;
            taken[sender] = taken[sender] + 1;
            chosen.add (newest_first[i]);
            count++;
        }
        for (var i = 0; i < newest_first.length && count < wanted; i++) {
            if (chosen.add (newest_first[i])) count++;
        }
        var picked = new GenericArray<Hit> ();
        foreach (var hit in newest_first.data) {
            if (hit in chosen) picked.add (hit);
        }
        return picked;
    }

    // How the message starts, which is often what was asked about
    private static string preview (Camel.MessageInfo info) {
        var text = (info.dup_preview () ?? "").replace ("\n", " ").replace ("\r", " ").strip ();
        if (text.char_count () > MAX_PREVIEW) text = text.substring (0, text.index_of_nth_char (MAX_PREVIEW));
        return text;
    }

    public async string search (string query, uint limit, BusName sender) throws DBusError, IOError {
        yield check (sender);
        return yield find (query, limit);
    }

    [DBus (visible = false)]
    public async string find (string query, uint limit) throws DBusError, IOError {
        app.hold ();
        var cancel = new Cancellable ();
        var clock = Timeout.add_seconds (SEARCH_SECONDS, () => {
            cancel.cancel ();
            return Source.CONTINUE;
        });
        try {
            var expressions = SearchQuery.parse (query).to_expressions (true);
            var expression = expressions.length == 0 ? "" : "(match-all (and " + string.joinv ("", expressions) + "))";
            var hits = new GenericArray<Hit> ();
            // A message filed in two places, as Gmail does, is listed once
            var seen = new GenericSet<string> (str_hash, str_equal);
            var missed = false;
            // Every account's inbox before any account's other folders: a large account must not use up the time before
            // another's inbox has been looked at
            var places = new GenericArray<Place> ();
            var later = new GenericArray<Place> ();
            foreach (var account in yield accounts ()) {
                // Held in a variable: walking the data of a passing array would read freed memory
                var names = yield folder_names (account);
                foreach (var name in names.data) {
                    var place = new Place () { account = account, name = name };
                    if (name.down () == "inbox") places.add (place); else later.add (place);
                }
            }
            foreach (var place in later.data) places.add (place);
            foreach (var place in places.data) {
                if (cancel.is_cancelled ()) {
                    missed = true;
                    break;
                }
                try {
                    var folder = yield open (place.account, place.name, cancel);
                    var matched = yield matches (folder, expression, cancel);
                    foreach (var uid in matched.data) {
                        var info = folder.get_message_info (uid);
                        if (info == null) continue;
                        var once = "%s %s %s".printf (place.account.service.uid, info.message_id.to_string (), info.subject ?? "");
                        if (info.message_id != 0 && !seen.add (once)) continue;
                        hits.add (new Hit () { info = info, id = "%s|%s|%s".printf (place.account.service.uid, place.name, uid) });
                    }
                } catch (Error e) {
                    debug ("%s: %s", place.name, e.message);
                    missed = true;
                }
            }
            hits.sort ((a, b) => a.info.date_sent > b.info.date_sent ? -1 : (a.info.date_sent < b.info.date_sent ? 1 : 0));

            var wanted = limit == 0 || limit > MAX_RESULTS ? MAX_RESULTS : (int) limit;
            var builder = new Json.Builder ();
            builder.begin_object ();
            builder.set_member_name ("incomplete").add_boolean_value (missed);
            builder.set_member_name ("messages").begin_array ();
            hits = pick (hits, wanted);
            for (var i = 0; i < hits.length; i++) {
                builder.begin_object ();
                builder.set_member_name ("id").add_string_value (hits[i].id);
                builder.set_member_name ("from").add_string_value (hits[i].info.from ?? "");
                builder.set_member_name ("subject").add_string_value (hits[i].info.subject ?? "");
                builder.set_member_name ("date").add_string_value (AskMail.date_text (hits[i].info));
                builder.set_member_name ("preview").add_string_value (preview (hits[i].info));
                builder.end_object ();
            }
            builder.end_array ().end_object ();
            return json (builder.get_root ());
        } finally {
            Source.remove (clock);
            app.release ();
        }
    }

    private async Camel.Folder locate (string id, out Backend.Account account, out string uid) throws Error {
        var first = id.index_of_char ('|');
        var last = id.last_index_of_char ('|');
        if (first <= 0 || last <= first + 1 || last == id.length - 1) {
            throw new IOError.INVALID_ARGUMENT ("That is not a message id. Use an id from mail.search.");
        }
        Backend.Account? found = null;
        foreach (var a in yield accounts ()) {
            if (a.service.uid == id.substring (0, first)) found = a;
        }
        if (found == null) throw new IOError.NOT_FOUND ("That message's account is gone.");
        account = found;
        uid = id.substring (last + 1);
        var folder = yield open (found, id.substring (first + 1, last - first - 1), new Cancellable ());
        if (folder.get_message_info (uid) == null) throw new IOError.NOT_FOUND ("That message was not found.");
        return folder;
    }

    private async void append (Json.Builder builder, Camel.Folder folder, string id, string uid) throws Error {
        var info = folder.get_message_info (uid);
        var mime = yield folder.get_message (uid, Priority.DEFAULT);
        var text = yield NeedsReply.read_text (mime);
        var encrypted = AskMail.is_encrypted (mime, text);
        if (text.char_count () > MAX_BODY) text = text.substring (0, text.index_of_nth_char (MAX_BODY));
        var addresses = new Gee.ArrayList<string> ();
        var from = AskMail.addresses_of (info.from, addresses);
        var to = AskMail.addresses_of (info.to, addresses);
        AskMail.addresses_of (info.cc, addresses);

        builder.begin_object ();
        builder.set_member_name ("id").add_string_value (id);
        builder.set_member_name ("from").add_string_value (from);
        builder.set_member_name ("to").add_string_value (to);
        builder.set_member_name ("subject").add_string_value (info.subject ?? "");
        builder.set_member_name ("date").add_string_value (AskMail.date_text (info));
        builder.set_member_name ("body").add_string_value (text);
        builder.set_member_name ("encrypted").add_boolean_value (encrypted);
        builder.set_member_name ("addresses").begin_array ();
        foreach (var address in addresses) builder.add_string_value (address);
        builder.end_array ().end_object ();
    }

    public async string read_message (string id, BusName sender) throws DBusError, IOError {
        yield check (sender);
        return yield message (id);
    }

    [DBus (visible = false)]
    public async string message (string id) throws DBusError, IOError {
        app.hold ();
        try {
            Backend.Account account;
            string uid;
            var folder = yield locate (id, out account, out uid);
            var builder = new Json.Builder ();
            yield append (builder, folder, id, uid);
            return json (builder.get_root ());
        } catch (IOError e) {
            throw e;
        } catch (Error e) {
            throw new IOError.FAILED (e.message);
        } finally {
            app.release ();
        }
    }

    private static bool related (Camel.MessageInfo info, GenericSet<string> thread) {
        if (info.message_id != 0 && thread.contains (info.message_id.to_string ())) return true;
        var references = info.dup_references ();
        for (var i = 0; references != null && i < references.length; i++) {
            if (thread.contains (references.index (i).to_string ())) return true;
        }
        return false;
    }

    /* The conversation a message belongs to, from its own folder and where replies are sent from, oldest first */
    public async string read_thread (string id, BusName sender) throws DBusError, IOError {
        yield check (sender);
        return yield thread (id);
    }

    [DBus (visible = false)]
    public async string thread (string id) throws DBusError, IOError {
        app.hold ();
        try {
            Backend.Account account;
            string uid;
            var folder = yield locate (id, out account, out uid);
            var target = folder.get_message_info (uid);
            var thread = new GenericSet<string> (str_hash, str_equal);
            if (target.message_id != 0) thread.add (target.message_id.to_string ());
            var references = target.dup_references ();
            for (var i = 0; references != null && i < references.length; i++) thread.add (references.index (i).to_string ());

            var names = yield folder_names (account);
            var hits = new GenericArray<Hit> ();
            var seen = new GenericSet<string> (str_hash, str_equal);
            var first = id.substring (id.index_of_char ('|') + 1, id.last_index_of_char ('|') - id.index_of_char ('|') - 1);
            var folders = new GenericArray<string> ();
            folders.add (first);
            foreach (var name in names.data) {
                var lower = name.down ();
                if (name != first && (lower == "inbox" || lower.contains ("sent"))) folders.add (name);
            }
            foreach (var name in folders.data) {
                var here = name == first ? folder : yield open (account, name, new Cancellable ());
                var all = here.dup_uids ();
                foreach (var other in all.data) {
                    var info = here.get_message_info (other);
                    if (info == null || !(related (info, thread) || (name == first && other == uid))) continue;
                    if (info.message_id != 0 && !seen.add (info.message_id.to_string ())) continue;
                    hits.add (new Hit () { info = info, id = "%s|%s|%s".printf (account.service.uid, name, other) });
                }
            }
            hits.sort ((a, b) => a.info.date_sent < b.info.date_sent ? -1 : (a.info.date_sent > b.info.date_sent ? 1 : 0));

            var builder = new Json.Builder ();
            builder.begin_array ();
            // The newest ones, when there are many
            for (var i = int.max (0, hits.length - MAX_THREAD); i < hits.length; i++) {
                var here = hits[i].id;
                var name = here.substring (here.index_of_char ('|') + 1, here.last_index_of_char ('|') - here.index_of_char ('|') - 1);
                yield append (builder, yield open (account, name, new Cancellable ()), here, here.substring (here.last_index_of_char ('|') + 1));
            }
            builder.end_array ();
            return json (builder.get_root ());
        } catch (IOError e) {
            throw e;
        } catch (Error e) {
            throw new IOError.FAILED (e.message);
        } finally {
            app.release ();
        }
    }

    /* Opens a composer, filled in. Nothing is sent: that is the Send button in that window. */
    public async void compose (string to, string cc, string subject, string body, string reply_to_id, BusName sender)
        throws DBusError, IOError {
        yield check (sender);
        yield draft (to, cc, subject, body, reply_to_id);
    }

    [DBus (visible = false)]
    public async void draft (string to, string cc, string subject, string body, string reply_to_id)
        throws DBusError, IOError {
        app.hold ();
        try {
            yield accounts ();
            Composer composer;
            if (reply_to_id == "") {
                var query = new StringBuilder ();
                if (cc != "") query.append ("cc=%s&".printf (Uri.escape_string (cc)));
                query.append ("subject=%s&body=%s".printf (Uri.escape_string (subject), Uri.escape_string (body)));
                composer = new Composer (to, query.str);
            } else {
                Backend.Account account;
                string uid;
                var folder = yield locate (reply_to_id, out account, out uid);
                var mime = yield folder.get_message (uid, Priority.DEFAULT);
                composer = new Composer.with_quote (Composer.Type.REPLY, folder.get_message_info (uid), mime, null);
                composer.prefill (to, cc, subject, body);
            }
            // The app stays for as long as the window does
            app.add_window (composer);
            composer.present ();
        } catch (IOError e) {
            throw e;
        } catch (Error e) {
            throw new IOError.FAILED (e.message);
        } finally {
            app.release ();
        }
    }
}
