# Opening files and payment links on desktop

The desktop app opens three kinds of request in the wallet on screen:

- a PSBT file, in Sign PSBT, which still asks for signers and a label before it loads;
- a transaction file, in that transaction's details, when the wallet has it;
- a `bitcoin:` payment link, in Send, as if the link were pasted into the recipient field.

A request arrives from a file dropped on the window, a file opened with the app, a `bitcoin:`
link the system opens with the app, or a path or link passed on the command line. Dart reads only
the file's bytes and hands them to Rust (`read_opened_file` in
`frostsnapp/rust/src/api/open_request.rs`), which decides what they hold. Send hands the link to
Rust the way it hands over a pasted one, and Rust reads the link's label (`payment_link_label`).

## The channel

The runners talk to `lib/desktop/desktop_files.dart` over the `frostsnap/desktop_files` method
channel.

| Direction | Method | Arguments |
|---|---|---|
| Dart to runner | `ready` | none. The runner holds requests until this arrives, so a file that launched the app isn't lost. |
| Runner to Dart | `open` | a list of file paths and `bitcoin:` links |
| Runner to Dart | `dragEntered`, `dragExited` | none. Dart shows a drop hint in between. |

A request waits while a page or dialog covers the home screen, and opens once it closes.

## macOS

- **Drop.** `MainFlutterWindow` registers for file URLs. The Flutter view takes no file drags,
  so a drop anywhere lands on the window.
- **Files and links.** `Info.plist` declares the `org.bitcoin.psbt` type (`.psbt`,
  `application/x-psbt`) with the app as an alternate handler, and the `bitcoin` URL scheme.
  `AppDelegate.application(_:open:)` receives both, from Finder, a browser or `open`.

To try a dev build without making it the system's handler, run
`open -a <path>/Frostsnap.app some.psbt` and drop a file on the window. Opening a `bitcoin:` link
with `open` goes to whichever app Launch Services picked as the scheme's handler.

## Linux

- **Drop.** `my_application.cc` makes the window a GTK drop target for `text/uri-list`.
- **Files and links.** The AppImage's desktop entry, named after the app id com.frostsnap so GNOME
  shows its notifications, declares `MimeType=application/x-psbt;x-scheme-handler/bitcoin;` and
  passes them after `--` with `%U`, and `usr/share/mime/packages/frostsnap-psbt.xml` names
  `*.psbt` files. A desktop that integrates AppImages registers both. The app reads `file://` URIs
  as paths.
- **Notifications.** GNotification, in eight fixed ids that payments take turns in, so turning
  amounts off or hiding the balance takes back every one shown. GNOME keeps the ids across runs.
  Other desktops forget them as the app quits, so a notification from an earlier run stays until
  the user dismisses it.

Each launch is its own instance (`G_APPLICATION_NON_UNIQUE`), so opening a file while the app
runs starts a second one until the app keeps to a single instance.

## Windows

- **Drop.** `FlutterWindow` accepts files with `DragAcceptFiles` and reads `WM_DROPFILES`.
  Windows sends no hover events for this kind of drop, so no drop hint shows.
- **Files and links.** The release is a zip with no installer, so nothing registers the app. An
  installer, or the user, adds these keys under `HKEY_CURRENT_USER\Software\Classes`:

  ```
  .psbt                                  (Default) = Frostsnap.Psbt
  Frostsnap.Psbt\shell\open\command      (Default) = "C:\path\to\Frostsnap.exe" -- "%1"
  bitcoin                                (Default) = URL:Bitcoin payment link
  bitcoin                                URL Protocol = ""
  bitcoin\shell\open\command             (Default) = "C:\path\to\Frostsnap.exe" -- "%1"
  ```

  The app reads the path or link from its command line. As on Linux, opening one while the app
  runs starts a second instance.

## Command-line arguments

On Windows and Linux, what follows a `--` is what to open, and options such as `--data-dir=`
count only before it. A link can carry a stray quote that splits it into more arguments, so
with a link among them, only links open, and a path to another computer never opens.
