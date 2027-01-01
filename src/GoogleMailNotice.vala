/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

/* Online Accounts' account of which permissions a Google account has */
[DBus (name = "org.orbylis.OnlineAccounts.Scopes")]
public interface Mail.GoogleScopes : GLib.Object {
    public abstract async void get_scopes (out string[] granted, out string[] missing) throws GLib.Error;
    public abstract async void request_scopes (string[] scopes) throws GLib.Error;
}

/*
 * Says so when a Google account was signed in without letting apps use its mail, which the server only shows as a
 * failed sign-in, and asks for it.
 */
public class Mail.GoogleMailNotice : Gtk.Box {
    private const string MAIL_SCOPE = "https://mail.google.com/";

    private class Lacking {
        public string name;
        public GoogleScopes scopes;
    }

    /* The account with this UID may now be connected to */
    public signal void allowed (string uid);

    private Gee.HashMap<string, Lacking> lacking = new Gee.HashMap<string, Lacking> ();
    private Gtk.InfoBar bar;
    private Gtk.Label label;

    construct {
        label = new Gtk.Label (null) {
            wrap = true,
            xalign = 0
        };

        bar = new Gtk.InfoBar () {
            message_type = WARNING,
            revealed = false,
            hexpand = true
        };
        bar.add_child (label);
        bar.add_button (_("Allow…"), Gtk.ResponseType.APPLY);
        bar.response.connect (() => allow.begin ());
        append (bar);
    }

    /* account_id is the account's in Online Accounts */
    public async void check (string uid, string name, string account_id) {
        try {
            GoogleScopes scopes = yield Bus.get_proxy (
                BusType.SESSION,
                "org.gnome.OnlineAccounts",
                "/org/gnome/OnlineAccounts/Accounts/" + account_id
            );

            string[] granted;
            string[] missing;
            yield scopes.get_scopes (out granted, out missing);
            if (MAIL_SCOPE in missing) {
                lacking[uid] = new Lacking () { name = name, scopes = scopes };
            } else {
                lacking.unset (uid);
            }
        } catch (Error e) {
            // Not a Google account, or Online Accounts without this
            debug ("No permissions to check for %s: %s", name, e.message);
        }

        update ();
    }

    public void forget (string uid) {
        lacking.unset (uid);
        update ();
    }

    /* One account at a time: the next shows once this one is answered */
    private void update () {
        foreach (var account in lacking.values) {
            label.label = _("Mail is not allowed to use %s.").printf (account.name);
            bar.revealed = true;
            return;
        }

        bar.revealed = false;
    }

    private async void allow () {
        foreach (var entry in lacking.entries) {
            var uid = entry.key;
            var account = entry.value;
            bar.sensitive = false;
            try {
                // Answers once the person has
                ((DBusProxy) account.scopes).g_default_timeout = int.MAX;
                yield account.scopes.request_scopes ({ MAIL_SCOPE });
                lacking.unset (uid);
                allowed (uid);
            } catch (Error e) {
                // Left out again, or not asked: the notice stays
                warning ("Could not ask for mail access: %s", e.message);
            }

            bar.sensitive = true;
            update ();
            return;
        }
    }
}
