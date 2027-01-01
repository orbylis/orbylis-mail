/* The notice for a Google account without mail access, over a stand-in for Online Accounts on a private bus */

[DBus (name = "org.orbylis.OnlineAccounts.Scopes")]
public class FakeScopes : Object {
    private const string MAIL_SCOPE = "https://mail.google.com/";

    [DBus (visible = false)]
    public bool has_mail = false;
    [DBus (visible = false)]
    public int requests = 0;

    public void get_scopes (out string[] granted, out string[] missing) throws Error {
        if (has_mail) {
            granted = { MAIL_SCOPE };
            missing = {};
        } else {
            granted = {};
            missing = { MAIL_SCOPE };
        }
    }

    public void request_scopes (string[] scopes) throws Error {
        requests++;
        has_mail = true;
    }
}

private FakeScopes scopes;
// Never stopped or freed, which would wait for the connection to it: GTestDBus's watcher ends it with the test
private TestDBus bus;

private void wait_for (owned BooleanFunc done) {
    var until = get_monotonic_time () + 10 * TimeSpan.SECOND;
    while (!done ()) {
        assert_true (get_monotonic_time () < until);
        MainContext.default ().iteration (false);
    }
}

private delegate bool BooleanFunc ();

private Gtk.Widget? find (Gtk.Widget root, Type type) {
    if (root.get_type ().is_a (type)) {
        return root;
    }

    for (var child = root.get_first_child (); child != null; child = child.get_next_sibling ()) {
        var found = find (child, type);
        if (found != null) {
            return found;
        }
    }

    return null;
}

private void test_missing_and_allowed () {
    var notice = new Mail.GoogleMailNotice ();
    var bar = (Gtk.InfoBar) find (notice, typeof (Gtk.InfoBar));
    assert_false (bar.revealed);

    var checked = false;
    notice.check.begin ("uid", "kim@example.test", "account_1", (obj, res) => {
        notice.check.end (res);
        checked = true;
    });
    wait_for (() => checked);
    assert_true (bar.revealed);

    string? allowed = null;
    notice.allowed.connect ((uid) => allowed = uid);
    bar.response (Gtk.ResponseType.APPLY);
    wait_for (() => allowed != null);
    assert_cmpstr (allowed, CompareOperator.EQ, "uid");
    assert_cmpint (scopes.requests, CompareOperator.EQ, 1);
    assert_false (bar.revealed);
}

private void test_other_accounts () {
    var notice = new Mail.GoogleMailNotice ();
    var checked = false;
    // Nothing answers at this path, as for an account that is not Google's
    notice.check.begin ("uid", "kim@example.test", "account_2", (obj, res) => {
        notice.check.end (res);
        checked = true;
    });
    wait_for (() => checked);
    assert_false (((Gtk.InfoBar) find (notice, typeof (Gtk.InfoBar))).revealed);
}

public int main (string[] args) {
    // Starting a private bus takes the display out of the environment
    var display = Environment.get_variable ("DISPLAY");
    bus = new TestDBus (TestDBusFlags.NONE);
    bus.up ();
    if (display != null) {
        Environment.set_variable ("DISPLAY", display, true);
    }

    Test.init (ref args);
    Gtk.init ();

    scopes = new FakeScopes ();
    try {
        var connection = Bus.get_sync (BusType.SESSION);
        connection.register_object ("/org/gnome/OnlineAccounts/Accounts/account_1", scopes);
        Bus.own_name_on_connection (connection, "org.gnome.OnlineAccounts", BusNameOwnerFlags.NONE);
    } catch (Error e) {
        error (e.message);
    }

    Test.add_func ("/google-notice/missing-and-allowed", test_missing_and_allowed);
    Test.add_func ("/google-notice/other-accounts", test_other_accounts);
    return Test.run ();
}
