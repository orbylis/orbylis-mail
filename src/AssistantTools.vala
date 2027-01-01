/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2027 Orbylis Desktop
 */

/**
 * What the desktop's assistant may do with mail, as org.orbylis.AssistantTools1: search, read a message or its
 * conversation, and open a filled-in composer for the person to send from. There is nothing here that sends, moves, marks
 * or deletes. Like any app's tools these answer every program outside a sandbox, and the assistant asks the person; Mail
 * answers nobody while AI is off.
 */
[DBus (name = "org.orbylis.AssistantTools1")]
public class Mail.AssistantTools : Object {
    private const string PATH = "/org/orbylis/AssistantTools";

    // Never emitted: what Mail offers does not change while it runs
    public signal void tools_changed ();

    private unowned AssistantService service;

    [DBus (visible = false)]
    public void export (AssistantService service, DBusConnection connection) {
        this.service = service;
        try {
            connection.register_object (PATH, this);
        } catch (IOError e) {
            warning ("The assistant cannot use Mail: %s", e.message);
        }
    }

    private static HashTable<string, Variant> dict () {
        return new HashTable<string, Variant> (str_hash, str_equal);
    }

    private static Variant permission (string id, string label, string description) {
        var d = new VariantDict ();
        d.insert ("id", "s", id);
        d.insert ("label", "s", label);
        d.insert ("description", "s", description);
        d.insert ("remember", "b", true);
        return d.end ();
    }

    private static Variant tool (string name, string kind, string permission, string title, string description,
                                 string schema, string[] watched = {}) {
        var d = new VariantDict ();
        d.insert ("name", "s", name);
        d.insert ("kind", "s", kind);
        d.insert_value ("permissions", new Variant.strv ({ permission }));
        d.insert ("title", "s", title);
        d.insert ("description", "s", description);
        d.insert ("input-schema", "s", schema);
        d.insert_value ("watched", new Variant.strv (watched));
        return d.end ();
    }

    public async HashTable<string, Variant> describe (HashTable<string, Variant> options) throws DBusError, IOError {
        service.touch ();
        var by_id = "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"string\"}},\"required\":[\"id\"]}";
        var result = dict ();
        result["version"] = new Variant.uint32 (1);
        result["permissions"] = new Variant.array (VariantType.VARDICT, {
            permission ("mail.read", _("Read your mail"), _("Search your mail and read your messages.")),
            permission ("mail.draft", _("Draft messages"), _("Open a filled-in message for you to look over and send."))
        });
        result["tools"] = new Variant.array (VariantType.VARDICT, {
            tool ("search", "read", "mail.read", _("Search your mail"),
                "Search the person's mail. Returns id, sender, subject, date and first words of matches.",
                "{\"type\":\"object\",\"properties\":{\"query\":{\"type\":\"string\"},\"limit\":{\"type\":\"integer\"}},\"required\":[\"query\"]}"),
            tool ("read_message", "read", "mail.read", _("Read a message"), "Read one message by id.", by_id),
            tool ("read_thread", "read", "mail.read", _("Read a conversation"),
                "Read every message of the conversation a message belongs to.", by_id),
            tool ("draft_reply", "draft", "mail.draft", _("Draft a reply to the sender"),
                "Draft a reply to the sender of a message. It opens in a compose window for the person to look over and send. Give the message id and the text of the reply; the address and subject are filled in.",
                "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"string\"},\"body\":{\"type\":\"string\"}},\"required\":[\"id\",\"body\"]}"),
            tool ("draft_new", "draft", "mail.draft", _("Draft a message"),
                "Draft a new message. It opens in a compose window for the person to look over and send.",
                "{\"type\":\"object\",\"properties\":{\"to\":{\"type\":\"string\"},\"cc\":{\"type\":\"string\"},\"subject\":{\"type\":\"string\"},\"body\":{\"type\":\"string\"}},\"required\":[\"to\",\"body\"]}",
                { "to", "cc" })
        });
        return result;
    }

    private static string word (Json.Object args, string key, bool needed = false) throws IOError {
        var node = args.get_member (key);
        var text = node != null && node.get_node_type () == Json.NodeType.VALUE && node.get_value_type () == typeof (string)
            ? node.get_string () : "";
        if (needed && text == "") throw new IOError.INVALID_ARGUMENT ("%s is missing".printf (key));
        return text;
    }

    private static Json.Node parse (string json) throws IOError {
        try {
            return Json.from_string (json);
        } catch (Error e) {
            throw new IOError.INVALID_ARGUMENT ("That is not JSON: %s".printf (e.message));
        }
    }

    // The address of a From header. The sender chooses the name in it, so a name must not vouch for an address: only what
    // is in the closing brackets counts, or a header that is nothing but an address
    private static string sender_address (string from) {
        var header = from.strip ();
        if (header.has_suffix (">")) {
            var open = header.last_index_of_char ('<');
            return open < 0 ? "" : header.substring (open + 1, header.length - open - 2).strip ();
        }
        return Regex.match_simple ("^[^\\s<>(),;:\"]+@[^\\s<>(),;:\"]+$", header) ? header : "";
    }

    // One message in words. What was encrypted for the person leaves their computers only by their own hand
    private static string format (Json.Object m, bool local, GenericArray<string> addresses) {
        foreach (var a in m.get_array_member ("addresses").get_elements ()) addresses.add (a.get_string ());
        var body = !local && m.get_boolean_member ("encrypted")
            ? "(This message is encrypted: only a model on your own computers may read it.)" : m.get_string_member ("body");
        return "id: %s\nFrom: %s\nTo: %s\nSubject: %s\nDate: %s\n\n%s".printf (m.get_string_member ("id"),
            m.get_string_member ("from"), m.get_string_member ("to"), m.get_string_member ("subject"),
            m.get_string_member ("date"), body);
    }

    public async HashTable<string, Variant> call_tool (string name, string arguments, HashTable<string, Variant> options)
        throws DBusError, IOError {
        // Held from the start: nothing else holds the app while the AI setting is waited for
        service.hold ();
        try {
            return yield run (name, arguments, options);
        } finally {
            service.release ();
        }
    }

    private async HashTable<string, Variant> run (string name, string arguments, HashTable<string, Variant> options)
        throws DBusError, IOError {
        yield service.require_ai ();
        var root = parse (arguments == "" ? "{}" : arguments);
        if (root.get_node_type () != Json.NodeType.OBJECT) throw new IOError.INVALID_ARGUMENT ("Give the arguments as an object.");
        var args = root.get_object ();
        var flag = options["local"];
        var local = flag != null && flag.is_of_type (VariantType.BOOLEAN) && flag.get_boolean ();
        var addresses = new GenericArray<string> ();
        var text = "";
        var summary = "";
        switch (name) {
            case "search":
                var limit = args.has_member ("limit") ? args.get_int_member ("limit") : 10;
                var found = parse (yield service.find (word (args, "query", true), (uint) limit.clamp (0, 1000))).get_object ();
                var lines = new StringBuilder ();
                foreach (var node in found.get_array_member ("messages").get_elements ()) {
                    var m = node.get_object ();
                    lines.append_printf ("%s | %s | %s | %s | %s\n", m.get_string_member ("id"), m.get_string_member ("from"),
                                         m.get_string_member ("subject"), m.get_string_member ("date"),
                                         m.get_string_member ("preview"));
                    var address = sender_address (m.get_string_member ("from"));
                    if (address != "") addresses.add (address);
                }
                text = lines.len > 0 ? lines.str : "No messages found.";
                if (found.get_boolean_member ("incomplete")) text += "(Not every folder could be searched: there may be more.)";
                break;
            case "read_message":
                text = format (parse (yield service.message (word (args, "id", true))).get_object (), local, addresses);
                break;
            case "read_thread":
                var whole = new StringBuilder ();
                foreach (var node in parse (yield service.thread (word (args, "id", true))).get_array ().get_elements ()) {
                    whole.append (format (node.get_object (), local, addresses) + "\n\n====\n\n");
                }
                text = whole.str;
                break;
            case "draft_reply":
                // The address and subject come from the message, never from the model
                yield service.draft ("", "", "", word (args, "body", true), word (args, "id", true));
                text = "The reply is open in Mail. The person decides whether to send it.";
                summary = _("Opened the draft in Mail");
                break;
            case "draft_new":
                yield service.draft (word (args, "to", true), word (args, "cc"), word (args, "subject"),
                                     word (args, "body", true), "");
                text = "The draft is open in Mail. The person decides whether to send it.";
                summary = _("Opened the draft in Mail");
                break;
            default:
                throw new IOError.NOT_FOUND ("Mail has no tool called %s.".printf (name));
        }
        var result = dict ();
        result["text"] = new Variant.string (text);
        result["summary"] = new Variant.string (summary);
        result["private"] = new Variant.boolean (true);
        string[] seen = {};
        foreach (var a in addresses.data) seen += a;
        result["visible"] = new Variant.strv (seen);
        return result;
    }

    // Mail offers nothing to take back or to stop: a search ends on its own after a time
    public async void undo (string undo_token) throws DBusError, IOError {
        throw new IOError.NOT_SUPPORTED ("Mail has nothing to undo.");
    }

    public async void cancel (string call_id) throws DBusError, IOError {
    }
}
