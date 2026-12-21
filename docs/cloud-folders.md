# Cloud folders

Strata Files discovers iCloud Drive and physical account folders exposed by installed sync apps in
`~/Library/CloudStorage`. Accounts appear under Locations unless already pinned in Favorites, and as roots in the
Folders sidebar. Discovery runs in the background at launch, when Strata Files becomes active, and when volumes change.
Different accounts stay separate. An app must be signed in and have created its local account folder; installing
the app alone creates no shortcut. Symlinks and hidden scratch folders are skipped.

Badges stand beside the name or on the icon. A cloud with a down arrow marks an item only in the cloud, a folder holding
one, or an outdated copy. A cloud without an arrow marks an item in both places, and one with an up arrow an upload,
including files waiting to upload. A circled down arrow marks a download in progress, and an exclamation mark a sync
problem. Hover over a badge for the specific state.

A folder is in both places only when everything in it is. iCloud reports just the folder itself, so Strata Files looks
through what it holds, without fetching anything: one thing only in the cloud, at any depth, gives the folder the down
arrow. The search stops at the first it finds, or after 10,000 items. Between reads, the items a pane has listed
update the folder at once, including in expanded folders and deeper columns.

List view has an iCloud Status column, hidden until chosen from the header's menu or View Options. While it shows, the
names carry no badge. Sorting by status puts transfers and sync issues first. States are read for the folders shown, not
for search results.

File Provider placeholders show the badge of an item only in the cloud. Download Now uses a coordinated read to ask the installed provider
to materialize an individual file. Reading and coordination run on a worker, and the chosen item and parent are
verified before requesting and after coordination. Links, replaced items and redirected parents are refused.
Provider folders can be browsed normally; making an entire folder available offline remains a provider action.

Local File Provider content is not assumed to have finished uploading. Strata Files does not invent an upload-complete
badge or expose Remove Download for that unknown state. Use Show in Finder for the provider's offline/online-only,
pinning and sharing controls. Apple restricts NSFileProviderManager to the provider's own extension and related
processes; Strata Files does not use private APIs or shell out to undocumented tools to bypass that boundary.

Download Now asks iCloud for each selected item once. If you select a folder and a file inside it, Strata Files asks
for the folder. Asking for a folder that is already here brings nothing in it, so each thing in it that is only in the
cloud is asked for too. The folder is checked again before each request, so nothing in one that took its place is asked
for. Requests go on while the pane shows another folder; closing the pane cancels those not made yet. A transfer already
accepted by iCloud continues.

Remove Download is offered for iCloud files that are current and uploaded, and for folders here at least in part. It
frees local space and keeps the cloud copy. Strata Files checks every chosen item before starting a batch. If one is no
longer eligible, the batch stops before any requests are sent. It checks each item, its parent and its sync status again
when its turn arrives. A stale copy or an unknown upload state cannot authorize removal. A provider can still refuse an
individual request after the batch starts.

## iCloud's transfers and space

The iCloud Drive row, in either sidebar mode, shows a progress pie while iCloud downloads or uploads, and a click lists
the files. The pie follows the progress macOS publishes for `~/Library/Mobile Documents` (`Progress.addSubscriber`). A
file's own progress is published only to subscribers of the folder it is in, so Strata Files follows iCloud Drive and the
iCloud folders open in panes, up to 64. While the list is open and files are missing from it, `brctl status` names the
other folders with unfinished files. That makes iCloud's daemon work for seconds, so it never runs while the list is
closed, and repeated searches wait 10 seconds, then twice as long each time up to 160. Files not found yet are counted as
waiting. Without a total from macOS, the pie adds up the listed files, or shows dots when they can't be added up.

Stop cancels a download through that same published progress, and is offered only where macOS says it can be cancelled.
The file stays in iCloud. Uploads have no Stop: iCloud publishes them as not cancellable.

In a folder kept in iCloud, the status bar shows the space left in the iCloud account, from `brctl quota`, read at most
once a minute. The disk's own figures stay in its tooltip.

macOS has no public call for either answer. `brctl` is Apple's command-line tool for iCloud Drive; its built-in help lists
both commands, its manual page doesn't. When an answer is missing or reads differently, the list has only the total and
the files in folders open in Strata Files, and the status bar shows no figure for iCloud.

When you browse, media details, child counts and previews skip files that require a download: reading any of such a file
downloads all of it. Its thumbnail comes from Quick Look, which has the picture iCloud keeps and doesn't fetch the file.
Once a file is local, visible views can request its details again.

Headless tests cover discovery, both sidebar modes, multiple accounts, pinned-folder deduplication, delayed
discovery, local/cloud-only state, coordinated reads and refused changes. Tests inject discovery and eviction;
they never sign into accounts or materialize real cloud files. Live provider verification remains necessary for
Google Drive, OneDrive and Dropbox before claiming compatibility with every account configuration, legacy sync
client, external-drive setup or provider-specific menu command.
