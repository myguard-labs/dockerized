# imapsieve: fires when a message is moved OUT of Junk (false positive rescued by
# the user). Pipes a copy to drp-report, which revokes it as HAM where supported
# (Razor/Pyzor; DCC has no network un-report). `:copy` leaves the move untouched.
require ["vnd.dovecot.pipe", "copy", "imapsieve", "environment"];

# imap.mailbox is where the message goes. Deleting spam, or copying it within Junk,
# does not make it ham. Add the names your users' mail programs use for the trash.
if not environment :matches "imap.mailbox"
    ["Junk", "Junk/*", "Junk.*", "Trash", "Trash/*", "Trash.*",
     "Deleted Items", "Deleted Messages"] {
  pipe :copy "drp-report" ["revoke"];
}
