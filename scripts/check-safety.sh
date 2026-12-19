#!/bin/zsh
# Fails the build if anything other than a person's click in a confirmation dialog could delete a photo, or if
# anything could reach the assistant (Claude Code or Codex) without the person's cloud choice (Settings > Privacy), or
# if the on-device chat (Apple Intelligence) could use anything but the on-device model and the same sandboxed tools.
cd "$(dirname "$0")/.."
case "$#:${1:-}" in
  0:|1:--source) ;;
  *) echo "Usage: scripts/check-safety.sh [--source]" >&2; exit 2 ;;
esac
fail=0
bad() { echo "SAFETY: $1"; fail=1; }

# 1. PhotoKit delete calls only in PhotoLibrary.mergeAndDelete
n=$(grep -rn "deleteAssets\|deleteAssetCollections" App/Sources Probe/Sources Tools --include='*.swift' | grep -v "^App/Sources/Library/Photos/PhotoLibrary.swift" | wc -l)
[[ $n -eq 0 ]] || bad "a PhotoKit delete call outside PhotoLibrary.swift"
# every function in PhotoLibrary.swift that calls deleteAssets must take a HumanDeleteConfirmation
n=$(grep -c "PHAssetChangeRequest.deleteAssets" App/Sources/Library/Photos/PhotoLibrary.swift)
c=$(grep -c "confirmation: HumanDeleteConfirmation" App/Sources/Library/Photos/PhotoLibrary.swift)
[[ $n -ge 1 && $c -ge $n ]] || bad "each PhotoKit delete in PhotoLibrary.swift must require a HumanDeleteConfirmation ($n deletes, $c guarded)"
tmp=$(mktemp)
awk '/^[[:space:]]*(static |private |@MainActor )*func [a-zA-Z]+/{sig=$0; open=($0 !~ /\{/); next} open{sig=sig $0; if ($0 ~ /\{/) open=0} /PHAssetChangeRequest.deleteAssets/{ if (sig !~ /confirmation: HumanDeleteConfirmation/) print "unguarded: " sig }' App/Sources/Library/Photos/PhotoLibrary.swift > $tmp
[[ -s $tmp ]] && { cat $tmp; bad "a delete function without a confirmation parameter"; }
rm -f $tmp
# ...and spend the confirmation (each photo once, within 10 minutes) before deleting
r=$(grep -c "confirmation.redeem(" App/Sources/Library/Photos/PhotoLibrary.swift)
[[ $r -ge $n ]] || bad "each delete must redeem its confirmation ($n deletes, $r redeemed)"

# 2. The confirmation can only be made in HumanConfirmation.swift, and only with fileprivate init
H=App/Sources/Library/Views/HumanConfirmation.swift
grep -rn "struct HumanDeleteConfirmation" App/Sources | grep -qv "Views/HumanConfirmation.swift" && bad "HumanDeleteConfirmation declared outside HumanConfirmation.swift"
grep -q "fileprivate init(uuids" $H || bad "HumanDeleteConfirmation init must be fileprivate"
grep -q "fileprivate static func fromDialogClick" $H || bad "fromDialogClick must be fileprivate"
grep -q "hidSystemState" $H || bad "the confirmation must come from a hardware (HID) mouse click"
#    only a person's action (a view's button or menu) opens the Delete dialog: never the chat, a plan or the worker
grep -rn "pendingDelete = " App/Sources --include='*.swift' | grep -v "^App/Sources/Library/Views/" | grep -v "func askToDelete" && bad "the Delete dialog opened from outside a view"

# 3. No agent-facing tool can delete, hide or trash; the chat gets only esoji's tools, no shell
grep -n "def " taste/src/taste/mcp_server.py | grep -i -E "delete|remove|trash|hide|erase|purge" && bad "an MCP tool name suggests deleting"
grep -rn -i "osascript\|AppleScript" taste/src | grep -i "delete" && bad "Python code scripting a delete"
grep -q '"--tools", "", "--allowedTools", "mcp__library"' App/Sources/Library/Services/ChatService.swift || bad "the chat must run with no built-in tools and only mcp__library"
#    Codex gets the same: a read-only sandbox, none of the person's own config (so no other MCP servers), no shell, web,
#    apps, plugins, hooks, images, browser, sub-agents or memories; esoji's tool server is its only one. The app's list
#    (CodexCommand.lockdown) and the worker's (CODEX_LOCKED_DOWN) must both hold every one of these.
for f in App/Sources/Library/Services/Codex.swift taste/src/taste/cloud.py; do
  for need in '"--ignore-user-config"' '"--ignore-rules"' 'sandbox_mode="read-only"' 'web_search="disabled"' 'history.persistence="none"' \
              '"shell_tool"' '"unified_exec"' '"apps"' '"multi_agent"' '"plugins"' '"hooks"' '"browser_use"' '"computer_use"' '"view_image"' '"memories"' '"image_generation"'; do
    grep -qF -- "$need" $f || bad "codex must run locked down: $need missing from $f"
  done
done
grep -q 'var a = \["exec"\] + (thread == nil ? \[\] : \["resume"\]) + lockdown' App/Sources/Library/Services/Codex.swift || bad "the chat's codex command must start from CodexCommand.lockdown"
grep -q 'args = \[codex, "exec", \*CODEX_LOCKED_DOWN, \*CODEX_HELPER' taste/src/taste/cloud.py || bad "the worker's codex helpers must run with CODEX_LOCKED_DOWN"
grep -q 'CODEX_HELPER = \["--ephemeral"' taste/src/taste/cloud.py || bad "the worker's codex helpers must save no session (--ephemeral)"
grep -rn "mcp_servers\." App/Sources taste/src | grep -v "^App/Sources/Library/Services/Codex.swift" && bad "an MCP server for codex configured outside CodexCommand"
grep -q 'args += \["--", prompt\]' App/Sources/Library/Services/ChatService.swift && grep -q '+ \["--", prompt\]' taste/src/taste/cloud.py || bad "claude prompts must follow -- (never read as options)"
grep -q '\["--", prompt\]' App/Sources/Library/Services/Codex.swift && grep -q 'args += \["--", prompt\]' taste/src/taste/cloud.py || bad "codex prompts must follow -- (never read as options)"

# 4. AppleScript sent from the app never deletes
grep -rn "NSAppleScript\|osascript" App/Sources --include='*.swift' -A3 | grep -i "delete" && bad "AppleScript in the app mentions delete"

# 5. The assistant (Claude Code or Codex) only with the person's consent for that provider
#    Python: only cloud.py starts claude or codex (it reads cloud.json first, which says off unless the person turned
#    the chosen provider on); everything goes through run_assistant
grep -rn -E '"-p"|which\("claude"\)|\["claude"' taste/src --include='*.py' | grep -v "taste/src/taste/cloud.py" | grep -v "# cloud: checked above" | grep -v '"/usr/bin/sandbox-exec", "-p"' && bad "Python starting claude outside cloud.py"
grep -rn -E 'which\("codex"\)|\["codex"|codex_path\(|CODEX_LOCKED_DOWN|"codex", "exec"' taste/src --include='*.py' | grep -v "taste/src/taste/cloud.py" && bad "Python starting codex outside cloud.py"
grep -rn -E 'cloud\._claude\(|cloud\._codex\(' taste/src --include='*.py' && bad "Python calling a provider directly instead of cloud.run_assistant"
grep -q 'if not allowed():' taste/src/taste/cloud.py || bad "cloud.run_assistant must check the cloud choice first"
grep -q 'return prov in PROVIDERS and p.get(prov) is True' taste/src/taste/cloud.py || bad "cloud.allowed must need consent for the chosen provider itself"
grep -q 'if prov == "codex" and not codex_ready(exe):' taste/src/taste/cloud.py || bad "the worker must check codex is signed in and new enough before asking it"
grep -q '"--strict-mcp-config"' taste/src/taste/cloud.py && grep -q '"--no-session-persistence"' taste/src/taste/cloud.py || bad "Claude helpers must run without MCP servers and without saved transcripts"
#    the chat's tool server: every tool behind the cloud choice
grep -q "@server.tool()" taste/src/taste/mcp_server.py && bad "an MCP tool registered without the cloud gate (use @tool)"
#    Swift: only the chat runs claude or codex with a prompt, and only after checking the choice for that provider
grep -rn "Subprocess(claude" App/Sources --include='*.swift' | grep -v "Services/ChatService.swift" && bad "Swift starting claude outside ChatService"
grep -rn "Subprocess(codex" App/Sources --include='*.swift' | grep -v "Services/ChatService.swift" && bad "Swift starting codex outside ChatService"
grep -rn "CodexCommand.chat(" App/Sources --include='*.swift' | grep -v "Services/ChatService.swift" && bad "a codex chat command built outside ChatService"
grep -rn '"exec"' App/Sources --include='*.swift' | grep -v "^App/Sources/Library/Services/Codex.swift" && bad "codex exec started outside CodexCommand"
grep -q 'Subprocess(codex, args, cwd: CodexHistory.workingDirectory, onlyCodexEnv: true)' App/Sources/Library/Services/ChatService.swift && grep -q 'let args = CodexCommand.chat(' App/Sources/Library/Services/ChatService.swift || bad "the chat must start codex only with CodexCommand.chat, in its own folder"
grep -q "guard CloudPolicy.allowed else" App/Sources/Library/Services/ChatService.swift || bad "the chat must check CloudPolicy.allowed before starting the assistant"
grep -q 'static var allowed: Bool { consented(provider) }' App/Sources/Library/Services/Privacy.swift || bad "CloudPolicy.allowed must be the chosen provider's own consent"
grep -q 'if let problem = await CodexCLI.shared.problem()' App/Sources/Library/Services/ChatService.swift || bad "the chat must check codex is signed in and new enough first"
#    no saved planner choice can turn Claude on by itself
grep -q 'var effectivePlanner' App/Sources/Library/AppState.swift || bad "searches must use effectivePlanner (the assistant only with consent)"
grep -q 'case "assistant": return CloudPolicy.allowed ? "assistant" : "off"' App/Sources/Library/AppState.swift || bad "the assistant planner must need consent (effectivePlanner)"
grep -n "planner: searchPlanner" App/Sources/Library/*.swift App/Sources/Library/*/*.swift && bad "a search passes searchPlanner instead of effectivePlanner"
#    Apple Intelligence (search understanding, and the on-device chat) runs on this Mac only: FoundationModels in two
#    files, its on-device model only (never Private Cloud Compute), and the worker never runs a model for "apple" (the
#    app sends the plan)
n=$(grep -rln "import FoundationModels" App/Sources --include='*.swift' | grep -v -x -e "App/Sources/Library/Services/OnDeviceSearch.swift" -e "App/Sources/Library/Services/OnDeviceChat.swift" | wc -l)
[[ $n -eq 0 ]] || bad "FoundationModels used outside OnDeviceSearch.swift and OnDeviceChat.swift"
grep -rn "PrivateCloudCompute" App/Sources --include='*.swift' && bad "search understanding must use the on-device model only (no Private Cloud Compute)"
grep -rln "PrivateCloudCompute" scripts Probe/Sources Tools 2>/dev/null | grep -v "^scripts/check-safety.sh$" && bad "Private Cloud Compute mentioned in a script or tool"
for f in App/Sources/Library/Services/OnDeviceSearch.swift App/Sources/Library/Services/OnDeviceChat.swift; do
  grep -n "LanguageModelSession(" $f | grep -v "LanguageModelSession(model: .default" && bad "$f: every session must name the on-device model (model: .default)"
  grep -n "SystemLanguageModel(" $f && bad "$f: only SystemLanguageModel.default, never another model"
done
grep -q 'if planned is None and planner == "apple":' taste/src/taste/worker.py || bad "the worker must ask the app for an apple plan, never make one"

#    The on-device chat (OnDeviceChat.swift, assistant "apple") reaches its tools only through ToolServerClient, which
#    starts exactly the sandboxed tool server Claude Code and Codex get (AgentSandbox.toolServer(), sandbox.sb) with a
#    minimal environment, and talks to it over stdio. None of these files uses the network.
OD=App/Sources/Library/Services/OnDeviceChat.swift; TS=App/Sources/Library/Services/ToolServerClient.swift
grep -nE "Subprocess\(|Process\(\)|posix_spawn|execv|system\(|NSTask|AgentSandbox" $OD && bad "the on-device chat must reach its tools only through ToolServerClient"
grep -q 'switch AgentSandbox.toolServer()' $TS || bad "ToolServerClient must start the tool server through AgentSandbox.toolServer()"
[[ $(grep -c "Subprocess(" $TS) -eq 1 ]] && grep -q 'Subprocess(server.command, server.args, env: e, onlyToolServerEnv: true, keepStdinOpen: true)' $TS || bad "ToolServerClient must start only AgentSandbox's command, with the minimal environment"
grep -nE 'Process\(\)|posix_spawn|execv|"mcp"' $TS && bad "ToolServerClient starting something other than AgentSandbox's tool server"
grep -q 'static let toolServerEnvKeys: Set<String> = \["HOME", "USER", "LOGNAME", "LANG", "TMPDIR"\]' App/Sources/Library/Services/Subprocess.swift || bad "the on-device chat's tool server must get only HOME, USER, LOGNAME, LANG, TMPDIR and LC_* of the app's environment"
grep -q 'ToolServerClient.launch(env: toolServerEnv)' App/Sources/Library/Services/ChatService.swift || bad "the on-device chat's tool server must get the chat's own environment (toolServerEnv, ESOJI_CONVERSATION)"
grep -rn "ToolServerClient.launch(" App/Sources --include='*.swift' | grep -v "Services/ChatService.swift" && bad "a tool server for the on-device chat started outside ChatService"
grep -rn "ESOJI_ASSISTANT" App/Sources --include='*.swift' | grep -v "^$TS" && bad "ESOJI_ASSISTANT set outside ToolServerClient (only the on-device chat's server may have it)"
grep -rn "ESOJI_ASSISTANT" taste/src --include='*.py' | grep -v "^taste/src/taste/cloud.py" && bad "ESOJI_ASSISTANT read outside cloud.on_device_chat"
for f in $OD $TS App/Sources/Library/Services/OnDeviceSearch.swift; do
  grep -nE "URLSession|URLRequest|NWConnection|NWListener|NWPathMonitor|import Network|CFStream|CFSocket|socket\(|getaddrinfo|https?://" $f && bad "$f must not use the network"
done
#    the tool server answers the on-device chat only while the person's choice is still "apple" and only when the app
#    started it for that chat; the worker never sends anything anywhere for "apple"
grep -q 'return os.environ.get("ESOJI_ASSISTANT") == "apple" and _policy().get("provider") == "apple"' taste/src/taste/cloud.py || bad "cloud.on_device_chat must need both the app's launch and the person's choice"
grep -q 'if not local and not cloud.allowed():' taste/src/taste/mcp_server.py && grep -q 'names = None if local or cloud.names_allowed() else _names()' taste/src/taste/mcp_server.py || bad "the tool gate may skip consent and aliases only for the on-device chat"
grep -q '^PROVIDERS = ("claude", "codex")$' taste/src/taste/cloud.py || bad "cloud.run_assistant must only ever run Claude Code or Codex (never for apple)"
#    the on-device chat's own tools (chat_tools.py: find_photos, when, refine, more) only read the index and keep set
#    handles: no SQL writes of their own, no network, no Photos; the check's guardrail switch is never set by the app
CT=taste/src/taste/chat_tools.py
grep -nE "INSERT|UPDATE |DELETE|DROP |\.commit\(|import (socket|urllib|requests|http)|osascript|photoscript" $CT && bad "chat_tools.py may only read the index (sets go through handles.py)"
grep -rn "checkDecline" App/Sources --include='*.swift' | grep -v "^$OD" && bad "OnDeviceChat.checkDecline is for scripts/check-on-device-chat.sh only"
#    a request to delete, edit or send photos is answered by esoji's own words before the model runs (never a tool
#    call), and points to the person's own Delete… in the grid; a proposal tool runs only when the words ask for one
grep -q 'if let no = Self.outOfScope(prompt) {' $OD && grep -q "esoji can't delete photos" $OD || bad "the on-device chat must answer delete requests itself (OnDeviceChat.outOfScope)"
grep -q 'OnDeviceChat.proposalWords, options' $OD || bad "the on-device chat may propose only when the words ask for an album or favorites"
#    ESOJI_TODAY (a benchmark's fixed day) is never set by the app
grep -rn "ESOJI_TODAY" App/Sources && bad "the app must not set ESOJI_TODAY (benchmarks only)"

# 6. The chat's tools run sandboxed (taste/src/taste/sandbox.sb): no network, writes only to the index
sb=taste/src/taste/sandbox.sb
grep -q '^(deny network\*)' $sb || bad "sandbox.sb must block the network (every socket, so name lookups too)"
grep -q '^(deny lsopen)' $sb || bad "sandbox.sb must keep the tool server from opening links and apps"
grep -q '_can_ask_resolver()' taste/src/taste/mcp_server.py || bad "the tool server must check at startup that it can't do name lookups"
grep -q '^(deny file-write\*)' $sb || bad "sandbox.sb must block file writes outside the index"
for d in .claude .codex .ssh; do grep -q "(param \"HOME\") \"/$d\")" $sb || bad "sandbox.sb must keep the tool server out of ~/$d"; done
grep -q 'AgentSandbox.toolServer()' App/Sources/Library/Services/ChatService.swift || bad "the chat's tool server must start through AgentSandbox"
grep -n '"taste", "mcp"\|"mcp"\]' App/Sources/Library/Services/ChatService.swift && bad "ChatService starting the tool server itself, outside the sandbox"
grep -q 'problem = confinement_problem()' taste/src/taste/mcp_server.py || bad "the tool server must refuse to run outside its sandbox"
#    the assistant's replies can't hold a link, and Apply only adds to the person's own albums
grep -q '\.link = nil' App/Sources/Library/Views/ChatPanel.swift || bad "chat replies must not render links"
grep -q 'editableAlbum(existingAlbumID)' App/Sources/Library/Photos/PhotoLibrary.swift || bad "applyAlbum must only add to the person's own regular albums"

# 7. claude and codex see only what they need of the environment (no inherited tokens or SSH agent)
n=$(grep -rn "Subprocess(claude" App/Sources --include='*.swift' | grep -vc "onlyClaudeEnv: true")
[[ $n -eq 0 ]] || bad "Swift starting claude with the app's whole environment (pass onlyClaudeEnv: true)"
n=$(grep -rn "Subprocess(codex" App/Sources --include='*.swift' | grep -vc "onlyCodexEnv: true")
[[ $n -eq 0 ]] || bad "Swift starting codex with the app's whole environment (pass onlyCodexEnv: true)"
grep -q 'p.environment = Subprocess.codexEnvironment()' App/Sources/Library/Services/Codex.swift || bad "codex's status and delete commands must get codexEnvironment()"
grep -q 'stdin=subprocess.DEVNULL, env=claude_env())' taste/src/taste/cloud.py || bad "cloud.run_assistant must start claude with claude_env()"
grep -q 'cwd=work, stdin=subprocess.DEVNULL, env=codex_env())' taste/src/taste/cloud.py || bad "cloud.run_assistant must start codex with codex_env(), in an empty folder"
#    a release runs the worker's code from the signed app bundle, never from a copy in a user-writable folder
grep -q 'static var tasteProject: URL { bundledTaste ?? repo.appendingPathComponent("taste") }' App/Sources/Library/Index/Models.swift || bad "a release must run the worker's code from its bundle"
grep -n "copyItem(at: src\|copyItem(at: bundledTaste" App/Sources/Library/Index/Models.swift && bad "the worker's code must not be copied out of the bundle"

# 8. Claude works with handles, not private details (taste/src/taste/handles.py, tests/test_handles.py)
#    every tool's answer goes through _outbound (aliases, no emails or phone numbers), and no tool returns photo ids
grep -q 'return _outbound(fn(\*args, \*\*kwargs), names)' taste/src/taste/mcp_server.py || bad "every chat tool's answer must go through _outbound"
grep -nE '"uuids"\s*:' taste/src/taste/mcp_server.py && bad "chat tools must return set handles, never photo ids"
grep -q 'ESOJI_CONVERSATION' App/Sources/Library/Services/ChatService.swift || bad "each chat conversation needs its own handles (ESOJI_CONVERSATION)"
grep -q 'outbound: outgoing(text)' App/Sources/Library/AppState.swift || bad "what the person types must go to Claude with People names as aliases"

# 9. Morning and Weekly esoji (taste/digest.py, Services/Digests.swift) only propose: the nightly job and the digest
#    worker never change Photos, never write a plan by themselves (the person's Review does), never reach the network
#    or the assistant, and the lock-screen text is counts only, written by digest.notification
DG=taste/src/taste/digest.py; DS=App/Sources/Library/Services/Digests.swift
grep -nE "INSERT INTO plans|UPDATE plans|DELETE FROM plans|osascript|subprocess|urllib|requests|socket|http|from \.cloud|import cloud|run_assistant" $DG && bad "the digest worker must only read the index and write digests"
grep -nE "PhotoLibrary|PHAssetChangeRequest|PHAssetCollectionChangeRequest|PHPhotoLibrary|performChanges|mergeAndDelete|applyAlbum|applyHearts|createPlan|HumanDelete|pendingDelete|deleteAssets" $DS && bad "the nightly digest job must never touch Photos or make plans"
grep -nE "URLSession|URLRequest|NWConnection|https?://|ChatService|CloudPolicy|OnDeviceChat" $DS && bad "the nightly digest job must not use the network or the assistant"
grep -q 'c.title = title' $DS && grep -q 'c.body = body' $DS && [[ $(grep -c "UNMutableNotificationContent()" $DS) -eq 1 ]] || bad "digest notifications must carry only the worker's counts-only title and body"
grep -rn "UNMutableNotificationContent\|UNNotificationRequest(" App/Sources --include='*.swift' | grep -v "^$DS" && bad "a notification posted outside Digests.swift"

# 10. esoji's own connection is the update check (Services/UpdateCheck.swift), by hand or automatically: one GET for
#     this repository's public latest release on api.github.com, with only an Accept header and an esoji/<version>
#     User-Agent. No body, no query, no cookies, nothing about the person or their photos; no other Swift file opens a
#     connection (Photos' own iCloud fetches, Claude Code and Codex are separate programs).
UC=App/Sources/Library/Services/UpdateCheck.swift
grep -rlE "URLSession|URLRequest|NWConnection|NWListener|NWPathMonitor|import Network|CFStream|CFSocket|socket\(|getaddrinfo|WKWebView|NSURLConnection" App/Sources --include='*.swift' | grep -v -x "$UC" && bad "a connection opened outside UpdateCheck.swift"
[[ $(grep -o "URLRequest(" $UC | wc -l) -eq 1 && $(grep -o "URLSession" $UC | wc -l) -eq 1 ]] && grep -qF 'try await URLSession.shared.data(for: req)' $UC || bad "UpdateCheck must make exactly one request"
grep -qF 'URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!' $UC && grep -qF 'static let repo = "santekotturi/esoji"' $UC || bad "UpdateCheck may only ask api.github.com for esoji's latest release"
[[ $(grep -o "setValue(" $UC | wc -l) -eq 2 ]] && grep -qF 'req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")' $UC && grep -qF 'req.setValue("esoji/\(current)", forHTTPHeaderField: "User-Agent")' $UC || bad "UpdateCheck may send only Accept and an esoji/<version> User-Agent"
grep -nE "httpBody|httpMethod|addValue|allHTTPHeaderFields|upload|queryItems|URLComponents|Cookie|httpAdditionalHeaders" $UC && bad "UpdateCheck must send nothing but the plain request"
grep -oE 'https?://[^"]+' $UC | grep -v '^https://api.github.com/repos/' && bad "UpdateCheck contacting something other than api.github.com"

# 11. The iPhone app (iPhone/Esoji) and EsojiCore (Core/). The phone deletes photos only as the Mac does: a
#     person's tap on the confirm button of esoji's own confirmation, shown for a specific list of photos (Duplicates
#     and Similar Shots), then iOS's own prompt. One function deletes (ConfirmedDelete.perform, Library/ConfirmedDelete.swift)
#     and it needs a HumanDeleteConfirmation, which only that button (Views/Cleanup/DeleteConfirmation.swift) can make,
#     bound to the exact photos the dialog counted and spent once. The Duplicates deck (Cleanup/DupDeck.swift,
#     Views/Cleanup/DupDeckScreen.swift) only marks: a right swipe writes a mark (Cleanup/DupMarks.swift, a list for the
#     tray), a left swipe Not Duplicates rows; deleting is the tray's one button (Views/Cleanup/DupTrayScreen.swift),
#     through the same confirmation. Remove a Person (2026-11-19, the owner's decision) adds one caller of that same
#     path: its review screen's Delete… button (Views/People/PersonReviewScreen.swift) asks for the plan of exactly the
#     photos ticked (CleanupModel.askToDeletePhotos → ConfirmedDelete.plan(photos:)), shows the same dialog, and its
#     confirm reaches the same CleanupModel.merge → ConfirmedDelete.perform. Hiding is Remove a Person's alone:
#     isHidden is set only in PhotoActions.hide / unhide, hide called only from that screen's Hide confirmation, unhide
#     only from its Undo and its Hidden by esoji list. Nothing edits a photo. The other changes to Photos are a
#     person's Favorite / Unfavorite and Add to Album (existing or new), in PhotoActions.swift. EsojiCore
#     never touches Photos, the network or a UI. Apple Intelligence is the on-device model only, in OnDeviceSearch.swift.
#     Connections: the model download, and place search's Apple Maps lookup (PlaceLookup.swift, only with the person's
#     setting on, only the typed place name). Remove a Person's face model is in the app bundle (no connection), and
#     what the person teaches its people grid is labels in the index that only regroup the circles.
PH=iPhone/Esoji; PA=$PH/Library/PhotoActions.swift; CD=$PH/Library/ConfirmedDelete.swift; DC=$PH/Views/Cleanup/DeleteConfirmation.swift
CM=$PH/Cleanup/CleanupModel.swift; DS=$PH/Views/Cleanup/DuplicatesScreen.swift
DD=$PH/Views/Cleanup/DupDeckScreen.swift; DT=$PH/Views/Cleanup/DupTrayScreen.swift; DQ=$PH/Cleanup/DupDeck.swift; MK=$PH/Cleanup/DupMarks.swift
PR=$PH/Views/People/PersonReviewScreen.swift; HB=$PH/Views/People/HiddenByEsojiScreen.swift; PS=$PH/Views/People/PeopleScreen.swift; PM=$PH/People/PeopleModel.swift
#    a PhotoKit delete only in ConfirmedDelete.swift, exactly one; no edit anywhere, and hiding only in PhotoActions
grep -rnE "deleteAssets|deleteAssetCollections|deleteCollectionLists|removeAssets|removeChildCollections|removeAllAssets" $PH Core/Sources Core/Tests --include='*.swift' | grep -v "^$CD:" && bad "a PhotoKit delete outside ConfirmedDelete.swift"
[[ $(grep -rhoE "deleteAssets\(" $PH Core/Sources --include='*.swift' | wc -l) -eq 1 && $(grep -c "PHAssetChangeRequest.deleteAssets(doomed as NSArray)" $CD) -eq 1 ]] || bad "exactly one PhotoKit delete call, in ConfirmedDelete.perform"
grep -nE "deleteAssetCollections|deleteCollectionLists|removeAssets|removeChildCollections|removeAllAssets" $CD && bad "ConfirmedDelete.swift may delete photos only (never albums, never take photos out of albums)"
grep -rnE "PHContentEditingOutput|contentEditingOutput|requestContentEditingInput|revertAssetContentToOriginal|creationRequestForAsset[^C]|PHAssetCreationRequest" $PH Core/Sources Core/Tests --include='*.swift' && bad "an edit call in the iPhone app or EsojiCore"
#    Remove a Person's hide: isHidden is set in exactly two lines, in PhotoActions.hide (true) and PhotoActions.unhide
#    (false); hide is called once, from the review screen's hideConfirmed, which only the Hide confirmation's button
#    calls (the plan it hides is the one the confirmation counted, made only by the Hide button); unhide only from the
#    review's Undo and Hidden by esoji's Unhide
grep -rnE "= *PHAssetChangeRequest\(for:" $PH Core/Sources --include='*.swift' && bad "a PhotoKit change request kept in a variable (its changes couldn't be checked line by line)"
grep -rnE "PHAssetChangeRequest.*isHidden|setValue\(.*[Hh]idden" $PH Core/Sources Core/Tests --include='*.swift' | grep -v -e "^$PA:[0-9]*: *for a in todo { PHAssetChangeRequest(for: a).isHidden = true }$" -e "^$PA:[0-9]*: *for a in todo { PHAssetChangeRequest(for: a).isHidden = false }$" && bad "a photo hidden or shown outside PhotoActions.hide / unhide"
[[ $(grep -c "PHAssetChangeRequest(for: a).isHidden = true" $PA) -eq 1 && $(grep -c "PHAssetChangeRequest(for: a).isHidden = false" $PA) -eq 1 ]] || bad "PhotoActions must hide in one line and show again in one line"
awk '/static func [a-zA-Z]+\(/{sig=$0} /isHidden = true/{ if (sig !~ /static func hide\(_ assets: \[PHAsset\]\)/) print "hides outside hide: " sig } /isHidden = false/{ if (sig !~ /static func unhide\(_ localIds: \[String\]/) print "shows outside unhide: " sig }' $PA | grep . && bad "isHidden set outside PhotoActions.hide / unhide"
grep -rn "PhotoActions.hide(" $PH --include='*.swift' | grep -v "^$PR:" && bad "PhotoActions.hide called outside Remove a Person's review"
[[ $(grep -c "PhotoActions.hide(" $PR) -eq 1 ]] && awk '/private func hideConfirmed\(_ p: HidePlan\) async \{/{f=1} f&&/^    }$/{f=0} f&&/PhotoActions.hide\(/{ok=1} END{exit !ok}' $PR || bad "the review hides only in hideConfirmed"
[[ $(grep -c "hideConfirmed(" $PR) -eq 2 ]] && grep -B2 "Task { await hideConfirmed(p) }" $PR | grep -qF 'Button("Hide \(DeleteConfirmationDialog.things(photos: p.photos, videos: p.videos, capitalized: true))") {' || bad "hideConfirmed may run only from the Hide confirmation's button"
grep -qF 'let assets = PhotoSource.assets(p.ids)' $PR && [[ $(grep -c "HidePlan(ids:" $PR) -eq 1 ]] && grep -B1 "hidePlan = HidePlan(ids: review.ticked" $PR | grep -qF "Button {" || bad "the Hide confirmation must be for the photos ticked, from the Hide button, and hide exactly those"
grep -rn "PhotoActions.unhide(" $PH --include='*.swift' | grep -v -e "^$PR:.*let shown = try await PhotoActions.unhide(last.ids, held: last.assets)" -e "^$HB:.*let shown = try await PhotoActions.unhide(b.ids)" && bad "PhotoActions.unhide called outside the review's Undo and Hidden by esoji"
[[ $(grep -c "undoHide()" $PR) -eq 2 ]] && grep -qF 'HideNotice(text: notice, undo: lastHide == nil ? nil : { Task { await undoHide() } })' $PR || bad "the review's Undo may show again only what it just hid"
#    the delete sits in perform(_:confirmation:), which spends the confirmation (exactly this plan's photos) before anything else
grep -qF 'static func perform(_ plan: DeletePlan, confirmation: HumanDeleteConfirmation) async -> Outcome {' $CD || bad "ConfirmedDelete.perform must require a HumanDeleteConfirmation"
awk '/func [a-zA-Z]+/{sig=$0} /PHAssetChangeRequest.deleteAssets/{ if (sig !~ /confirmation: HumanDeleteConfirmation/) print "unguarded: " sig }' $CD | grep . && bad "a delete in a function without a confirmation parameter"
awk '/static func perform\(_ plan: DeletePlan, confirmation: HumanDeleteConfirmation\)/{f=1} f&&/guard confirmation.redeem\(plan\) else \{ out.notConfirmed = true; return out \}/{ok=1} f&&/performChanges/{ if (!ok) print "deletes before redeeming"; exit }' $CD | grep . && bad "perform must redeem the confirmation before changing Photos"
grep -q 'guard confirmation.redeem(plan) else { out.notConfirmed = true; return out }' $CD || bad "perform must redeem the confirmation first"
grep -q 'guard doomed.count == listed.count else { out.changed = true; break }' $CD || bad "perform must delete exactly what the dialog counted"
#    the confirmation: declared in DeleteConfirmation.swift only, a fileprivate init, made only by the dialog's confirm
#    button (fromConfirmTap, called once, in that button's action), bound to the plan's exact photos, spent once
grep -rn "struct HumanDeleteConfirmation" $PH Core/Sources --include='*.swift' | grep -v "^$DC:" && bad "HumanDeleteConfirmation declared outside DeleteConfirmation.swift"
grep -q "fileprivate init(plan: DeletePlan)" $DC || bad "HumanDeleteConfirmation's init must be fileprivate"
grep -q "@MainActor fileprivate static func fromConfirmTap(_ plan: DeletePlan, shownAt: Date) -> HumanDeleteConfirmation?" $DC || bad "fromConfirmTap must be fileprivate"
grep -rn "HumanDeleteConfirmation(" $PH --include='*.swift' | grep -v "^$DC:" && bad "a HumanDeleteConfirmation made outside DeleteConfirmation.swift"
[[ $(grep -c "HumanDeleteConfirmation(plan: plan)" $DC) -eq 1 && $(grep -c "HumanDeleteConfirmation(" $DC) -eq 1 ]] || bad "the confirmation may be made in one place only (fromConfirmTap)"
grep -rn "fromConfirmTap(" $PH --include='*.swift' | grep -v "^$DC:" && bad "fromConfirmTap called outside the confirmation dialog"
[[ $(grep -c "fromConfirmTap(" $DC) -eq 2 ]] && grep -qF 'Button(Self.button(p), role: .destructive) {' $DC && grep -qF 'if let ok = HumanDeleteConfirmation.fromConfirmTap(p, shownAt: shownAt) { confirmed(p, ok) } else { refused() }' $DC || bad "only the dialog's Delete button may make the confirmation"
grep -qF 'guard plan.id == planID, Set(plan.removeIDs) == ids, plan.removeIDs.count == count,' $DC && grep -qF 'return Self.lock.withLock { Self.spent.insert(id).inserted }' $DC || bad "the confirmation must bind the plan's exact photos and be spent once"
grep -qF 'guard UIApplication.shared.applicationState == .active, Date().timeIntervalSince(shownAt) >= 0.5,' $DC || bad "the confirm tap must come with the app in front and the dialog on screen"
#    every caller: the dialog is shown only by CleanupModel.askToMerge, from DuplicatesScreen's Merge / Merge All /
#    Delete All… buttons, the Duplicates deck's Merge All… (… menu, true copies only) and the tray's Delete button,
#    and by CleanupModel.askToDeletePhotos, from Remove a Person's Delete… button; its confirm reaches
#    CleanupModel.merge, the only caller of ConfirmedDelete.perform
grep -rn "DeleteConfirmationDialog(" $PH --include='*.swift' | grep -v -e "^$DC:" -e "^$DS:" -e "^$DD:" -e "^$DT:" -e "^$PR:" && bad "esoji's delete confirmation shown outside Duplicates / Similar Shots (list, deck's Merge All, tray) and Remove a Person's review"
grep -rn "ConfirmedDelete.perform(" $PH --include='*.swift' | grep -v "^$CM:" && bad "ConfirmedDelete.perform called outside CleanupModel.merge"
[[ $(grep -c "ConfirmedDelete.perform(" $CM) -eq 1 ]] || bad "CleanupModel calls ConfirmedDelete.perform once (merge)"
grep -rnE "\.merge\([^)]*confirmation:" $PH --include='*.swift' | grep -v -e "^$CM:.*ConfirmedDelete" -e "^$DS:.*confirmed: { plan, ok in cleanup.merge(plan, confirmation: ok) }" -e "^$DD:.*confirmed: { plan, ok in cleanup.merge(plan, confirmation: ok) }" -e "^$DT:.*confirmed: { plan, ok in cleanup.merge(plan, confirmation: ok) }" -e "^$PR:.*confirmed: { plan, ok in cleanup.merge(plan, confirmation: ok) }" && bad "a merge started from anywhere but the confirmation's Delete button"
grep -rn "askToMerge(" $PH --include='*.swift' | grep -v -e "^$DS:" -e "^$DD:" -e "^$DT:" -e "func askToMerge" && bad "the delete confirmation asked for from outside the Duplicates screens' buttons"
#    Remove a Person's one way in: its Delete… button, for exactly the photos ticked on screen; the plan is
#    ConfirmedDelete.plan(photos:) (no keeper logic), made only there
grep -rn "askToDeletePhotos(" $PH --include='*.swift' | grep -v -e "^$CM:.*func askToDeletePhotos" -e "^$PR:" && bad "Remove a Person's delete confirmation asked for from outside its review screen"
[[ $(grep -c "askToDeletePhotos(" $PR) -eq 1 ]] && grep -A1 'Button(role: .destructive) {' $PR | grep -qF 'cleanup.askToDeletePhotos(review.ticked, from: "person")' || bad "the review may ask for the delete confirmation only from its Delete… button, for the photos ticked"
grep -rn "ConfirmedDelete.plan(photos:" $PH --include='*.swift' | grep -v "^$CM:.*let plan = await ConfirmedDelete.plan(photos: ids)" && bad "a delete plan for chosen photos made outside CleanupModel.askToDeletePhotos"
[[ $(grep -c "role: .destructive" $PR) -eq 1 ]] || bad "the review has exactly one destructive button (Delete…)"
#    the deck asks only for Merge All (true copies), the tray only from its Delete button, with the marks checked
#    against the groups as they are now (DupMarks.validated) right before; nothing else reads marks into a plan
[[ $(grep -c "askToMerge(" $DD) -eq 1 ]] && grep -qF 'Button { cleanup.askToMerge(groups, kind: kind, from: "deck") } label: {' $DD && grep -B3 'askToMerge(groups, kind: kind, from: "deck")' $DD | grep -qF 'if kind == "duplicates" {' || bad "the Duplicates deck may ask for the confirmation only from Merge All… (true copies)"
[[ $(grep -c "askToMerge(" $DT) -eq 1 ]] && grep -A2 'Button(role: .destructive) {' $DT | grep -qF 'let c = marks.validated(kind, groups: cleanup.groups(kind))' && grep -A3 'Button(role: .destructive) {' $DT | grep -qF 'cleanup.askToMerge(c.groups, kind: kind, from: "tray")' || bad "the tray may ask for the confirmation only from its Delete button, with freshly validated marks"
grep -rn "\.validated(" $PH --include='*.swift' | grep -v "^$DT:" && bad "stored marks read into a plan outside the tray's Delete button"
grep -qF 'guard var g = byID[m.groupID], g.ids.count >= 2, g.ids.contains(m.keep) else { stale.append(m); continue }' $MK && grep -qF 'guard !g.toDelete.contains(m.keep), g.toDelete.count < g.ids.count else { stale.append(m); continue }' $MK && grep -qF 'g.alsoKeep = present.subtracting(marked).subtracting([m.keep])' $MK || bad "DupMarks.validated must drop marks whose group is gone or changed, keep the kept photo and every unmarked one"
[[ $(grep -c "role: .destructive" $DT) -eq 1 ]] || bad "the tray has exactly one destructive button (Delete)"
#    swipes only mark: the deck, its model and the mark store never reach the delete path or change Photos (a right
#    swipe is DupMarks.mark, a left swipe CleanupModel.keepAll's index rows), and the card's swipe never looks like
#    deleting (no red, no bin, no destructive role: that's the tray's Delete button and the confirmation only)
grep -nE "ConfirmedDelete|HumanDeleteConfirmation|DeletePlan|DeleteConfirmationDialog|askToMerge|\.merge\(|performChanges|PHAssetChangeRequest|PHPhotoLibrary\.shared|PhotoActions|\.pending\b" $DQ $MK $PH/Cleanup/PhotoFacts.swift | grep -vE '^[^:]+:[0-9]+: *//' && bad "the Duplicates deck's model and marks must not reach the delete path or change Photos"
grep -qF 'marks.mark(m)' $DQ && grep -qF 'cleanup.keepAll(g)' $DQ || bad "a Duplicates deck swipe may only mark (right) or keep all (left)"
grep -nE '\.red\b|Color\.red|role: \.destructive|"trash|systemName: "(xmark\.)?bin' $DD && bad "the Duplicates deck's card and swipe must not look like deleting (red and the bin are the tray's Delete button only)"
grep -nE "PhotoActions|performChanges|PHAssetChangeRequest|PHPhotoLibrary\.shared" $DD $DT && bad "the Duplicates deck and tray must not change Photos themselves"
grep -rnE "\.pending = [^n]" $PH --include='*.swift' && bad "the delete confirmation opened from outside CleanupModel.askToMerge"
grep -nE "pending = [^n]" $CM | grep -v "pending = plan$" && bad "the delete confirmation opened from outside CleanupModel.askToMerge"
grep -rn "DeletePlan(" $PH --include='*.swift' | grep -v "^$CD:" && bad "a delete plan made outside ConfirmedDelete.plan (the dialog's counts must be the plan's own)"
#    nothing else reaches the delete: EsojiCore, indexing and background work, search (and its benchmark), taste, the
#    app's start-up and launch arguments, sync-to-be; no App Intents, Shortcuts or URL handling anywhere
grep -rnE "ConfirmedDelete|HumanDeleteConfirmation|DeletePlan|DeleteConfirmationDialog|askToMerge|CleanupModel|DupMarks|DupDeck" Core/Sources $PH/Index $PH/Search $PH/Taste $PH/Views/Taste $PH/Deck $PH/Views/Deck $PH/AppModel.swift $PH/EsojiApp.swift $PH/LibraryChanges.swift $PH/Stats.swift $PH/PhotoSource.swift $PH/ModelDownloader.swift $PH/Embedder.swift $PH/CoreMLEmbedder.swift --include='*.swift' && bad "deleting reachable from the index, background work, search, taste or start-up"
grep -nE "ProcessInfo|CommandLine|arguments|UserDefaults|AppStorage|onOpenURL|NSUserActivity|BGTask|Timer|DispatchQueue.main.asyncAfter" $CD $DC $CM $DS $DD $DT $DQ $MK $PR $HB $PM $PS && bad "the delete and hide paths must not read launch arguments, settings or timers"
#    Remove a Person's ticks are never stored: the model and screens keep them in memory only (a tick is a grid's
#    selection while the screen is open), so nothing saved can become a hide or a delete without the person's tap; the
#    model and the people grid never reach Photos' changes or the delete path; Hidden by esoji only unhides
grep -nE "PhotoActions|ConfirmedDelete|HumanDeleteConfirmation|DeletePlan|DeleteConfirmationDialog\(|askTo|\.merge\(|performChanges|PHAssetChangeRequest|PHPhotoLibrary\.shared|write\(to|FileManager|JSONEncoder|setMeta|recordHidden|recordShown" $PM $PS && bad "Remove a Person's model and people grid must only read (no Photos changes, no delete path, nothing stored)"
grep -nE "PhotoActions\.(hide|setFavorite|add)|ConfirmedDelete|HumanDeleteConfirmation|DeleteConfirmationDialog\(|askTo|\.merge\(|performChanges|PHAssetChangeRequest" $HB && bad "Hidden by esoji may only unhide"
#    What the person teaches the people grid (Same Person, This Is Me, Hide from This List) is stored, as labels on
#    faces (Core's PeopleLabels: the phone's face_labels and face_label_info tables), and only regroups the circles:
#    PeopleLabels writes those two tables and nothing else; LibraryIndex's samePerson / setMe / hideFromList call only
#    PeopleLabels; a label never reaches the review's ticks, a hide, Hidden by esoji's record or the delete path
PLB=Core/Sources/EsojiCore/PeopleLabels.swift; LF=$PH/Index/LibraryIndex+Faces.swift
[[ -f $PLB ]] || bad "PeopleLabels.swift moved (the teach-it rules must still cover it)"
grep -noE "(INSERT( OR REPLACE)? INTO|UPDATE|DELETE FROM|DROP TABLE|ALTER TABLE) [a-z_]+" $PLB | grep -vE ":(INSERT( OR REPLACE)? INTO|UPDATE|DELETE FROM) face_label(s|_info)$" && bad "PeopleLabels may write only face_labels and face_label_info"
grep -nE "isHidden|PhotoActions|HiddenBatches|hidden_batches|faces_scanned|DELETE FROM faces|ConfirmedDelete|DeletePlan|plans|feedback" $PLB && bad "PeopleLabels must not reach Photos, hiding, the hidden record, the faces or plans"
for f in samePerson restoreLabels forgetLabels setMe hideFromList; do
  awk -v f="$f" '$0 ~ "func "f"\\(" {on=1} on {print} on && /^    }$/ {exit}' $LF | grep -nE "HiddenBatches|recordHidden|recordShown|PhotoActions|isHidden|review\(|Faces\.write|useModel|INSERT|UPDATE |DELETE" && bad "LibraryIndex.$f may only write the person's labels (PeopleLabels)"
done
grep -nE "PeopleLabels|samePerson|setMe|hideFromList|\.hidden\b|\.me\b|labels" $PR $HB $PA $CD $DC $CM && bad "the review, Hidden by esoji and the hide and delete paths must not read the person's labels"
awk '/final class PersonReview/{on=1} on' $PM | grep -nE "PeopleLabels|samePerson|setMe|hideFromList|\.hidden\b|\.me\b|labels" && bad "PersonReview's ticks must not come from the person's labels"
grep -nE "review\(" $LF | grep -nE "labels|\.hidden|\.me\b" && bad "the review's photos must not depend on the person's labels"
#    the face-identity model (FaceNet, MIT; FaceModel/) is bundled: loaded from the app only, never downloaded, and the
#    face scan opens no connection (the phone's connections stay the model download and Apple Maps lookups)
FI=$PH/Index/FaceIdentity.swift; FS=$PH/Index/FaceScan.swift
[[ -s $PH/FaceModel/LICENSE.md ]] || bad "missing FaceNet licence"
if [[ "${1:-}" != --source ]]; then
  model=$PH/FaceModel/FaceNet.mlpackage
  [[ -s $model/Manifest.json && -s $model/Data/com.apple.CoreML/model.mlmodel && -s $model/Data/com.apple.CoreML/weights/weight.bin ]] || bad "missing FaceNet package; run scripts/bootstrap-face.sh"
fi
grep -qF 'guard let url = Bundle.main.url(forResource: "FaceNet", withExtension: "mlmodelc") else { return nil }' $FI || bad "FaceIdentity must load the bundled model only"
grep -nE "https?://|URL\(string|URLSession|URLRequest|downloadTask|compileModel|ModelDownloader" $FI $FS && bad "the face scan and its model must not download or connect"
grep -nE "FaceNet|FaceIdentity|faces_model" $PH/ModelDownloader.swift && bad "the face model is bundled, never downloaded"
#    the face scan, the grouping, Core, the index, background runs, launch, search, digests, taste and the decks never
#    reach hiding or Remove a Person's delete
grep -rnE "PhotoActions\.(hide|unhide)|PHAssetChangeRequest.*isHidden|askToDeletePhotos|plan\(photos:|PersonReview|HidePlan|hideConfirmed|undoHide" Core/Sources $PH/Index $PH/Search $PH/Taste $PH/Views/Taste $PH/Deck $PH/Views/Deck $PH/Cleanup/DupDeck.swift $PH/Cleanup/DupMarks.swift $PH/AppModel.swift $PH/EsojiApp.swift $PH/LibraryChanges.swift $PH/Stats.swift $PH/PhotoSource.swift $PH/ModelDownloader.swift --include='*.swift' && bad "hiding or Remove a Person's delete reachable from the face scan, Core, background work, search, digests, taste or the decks"
grep -rlnE "import AppIntents|AppShortcutsProvider|onOpenURL|CFBundleURLTypes|application\(_:open" $PH iPhone/project.yml && bad "no App Intents, Shortcuts or URL handling in the iPhone app (nothing outside a tap may start a delete)"
grep -q "NSPhotoLibraryUsageDescription: .*hides and deletes only the photos you confirm: hiding in Remove a Person, deleting in Duplicates, Similar Shots and Remove a Person" iPhone/project.yml && grep -q "NSPhotoLibraryUsageDescription: .*esoji never edits or uploads a photo" iPhone/project.yml || bad "the photo-library usage string must say the app hides and deletes only the photos you confirm, and where"
#    Photos changes only in PhotoActions.swift (favorite, add to album, new album, hide, unhide) and ConfirmedDelete.swift (a merge:
#    the kept photo's favorite and albums, then the delete), each from a tap
grep -rlnE "performChanges|PHAssetChangeRequest|PHAssetCollectionChangeRequest|PHCollectionListChangeRequest|PHPhotoLibrary\.shared\(\)\.perform" $PH --include='*.swift' | grep -v -x -e "$PA" -e "$CD" && bad "the iPhone app changes Photos outside PhotoActions.swift and ConfirmedDelete.swift"
grep -n "PHAssetChangeRequest" $PA | grep -v -e "PHAssetChangeRequest(for: a).isFavorite = on" -e "PHAssetChangeRequest(for: a).isHidden = true" -e "PHAssetChangeRequest(for: a).isHidden = false" && bad "PhotoActions.swift: an asset change other than favorite, hide and unhide"
grep -n "PHAssetCollectionChangeRequest" $PA | grep -v -e "PHAssetCollectionChangeRequest(for: album)?.addAssets(" -e "PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)" && bad "PhotoActions.swift: an album change other than adding to one or making one"
[[ $(grep -c "performChanges" $PA) -eq 5 ]] || bad "PhotoActions.swift must hold exactly the five changes (favorite, add to album, new album, hide, unhide)"
grep -n "PHAssetChangeRequest" $CD | grep -v -e "PHAssetChangeRequest(for: k).isFavorite = true" -e "PHAssetChangeRequest.deleteAssets(doomed as NSArray)" -e "^[0-9]*: *//" && bad "ConfirmedDelete.swift: an asset change other than the kept photo's favorite and the delete"
grep -n "PHAssetCollectionChangeRequest" $CD | grep -v "PHAssetCollectionChangeRequest(for: album)?.addAssets(\[k\] as NSArray)" && bad "ConfirmedDelete.swift: an album change other than adding the kept photo"
[[ $(grep -c "performChanges" $CD) -eq 1 ]] || bad "ConfirmedDelete.swift must hold exactly one change (the merge)"
grep -rnE "^import (Photos|PhotosUI|UIKit|AppKit|SwiftUI|Network|FoundationModels)|URLSession|URLRequest|NWConnection" Core/Sources --include='*.swift' && bad "EsojiCore must not touch Photos, a UI, a model or the network"
n=$(grep -rln "import FoundationModels" $PH --include='*.swift' | grep -v -x "$PH/Search/OnDeviceSearch.swift" | wc -l)
[[ $n -eq 0 ]] || bad "FoundationModels used on the iPhone outside OnDeviceSearch.swift"
grep -n "LanguageModelSession(" $PH/Search/OnDeviceSearch.swift | grep -v "LanguageModelSession(model: .default" && bad "iPhone search understanding must use the on-device model (model: .default)"
grep -rn "PrivateCloudCompute\|SystemLanguageModel(" $PH --include='*.swift' && bad "iPhone search understanding must use only SystemLanguageModel.default (no Private Cloud Compute)"
grep -rlE "URLSession|URLRequest|NWConnection|NWListener|import Network|CFStream|CFSocket|socket\(|WKWebView" $PH --include='*.swift' | grep -v -x "$PH/ModelDownloader.swift" && bad "the iPhone app opens a connection outside ModelDownloader.swift (the model download)"
#    place search (Search/PlaceLookup.swift): MapKit in that one file and nowhere else; it reads the person's setting
#    itself and returns before any request when it's off; one forward lookup of the typed name with nothing else set
#    (no region hint, no locale); never reverse geocoding (a photo's coordinates to a name), never another geocoder or
#    Maps search, and never the phone's own location (no Core Location manager or permission, no usage string)
PL=$PH/Search/PlaceLookup.swift
grep -rlE "import MapKit|import _MapKit|MKGeocodingRequest|MKMapItem|MKLocalSearch|MKLocalPointsOfInterest|MKLookAround|MKDirections|GeoToolbox" $PH Core/Sources --include='*.swift' | grep -v -x "$PL" && bad "MapKit used outside PlaceLookup.swift"
grep -rnE "MKReverseGeocodingRequest|reverseGeocode|CLGeocoder|MKLocalSearch|MKLocalSearchCompleter|PlaceDescriptor" $PH Core/Sources --include='*.swift' && bad "reverse geocoding, CLGeocoder or a Maps search on the phone (only PlaceLookup's forward lookup of a typed name)"
grep -q 'guard UserDefaults.standard.bool(forKey: settingKey) else { return .off }' $PL || bad "PlaceLookup must read the person's setting itself and send nothing when it's off"
awk '/static func look\(up name: String\)/{f=1} f&&/MKGeocodingRequest\(/{print "request before the setting check"; exit} f&&/guard UserDefaults.standard.bool\(forKey: settingKey\) else \{ return .off \}/{exit}' $PL | grep -q . && bad "PlaceLookup must check the setting before making a request"
[[ $(grep -c "MKGeocodingRequest(" $PL) -eq 1 ]] && grep -qF 'guard let request = MKGeocodingRequest(addressString: name) else' $PL || bad "PlaceLookup must make exactly one request, for the typed name"
grep -nE "\.region *=|preferredLocale|MKMapItem\.forCurrentLocation|mapItemForCurrentLocation" $PL && bad "PlaceLookup must send only the place name (no region hint, locale or current location)"
grep -rnE "CLLocationManager|CLServiceSession|CLLocationUpdate|CLMonitor|requestWhenInUseAuthorization|requestAlwaysAuthorization|requestTemporaryFullAccuracyAuthorization|startUpdatingLocation|requestLocation\(" $PH Core/Sources --include='*.swift' && bad "the iPhone app must not ask for or read the phone's location"
grep -nE "NSLocation[A-Za-z]*UsageDescription" iPhone/project.yml $PH/Info.plist && bad "the iPhone app must not declare a location permission"
grep -rn "PlaceLookup.look(up:" $PH --include='*.swift' | grep -v -e "^$PL:" -e "^$PH/Search/PlaceResolver.swift:" && bad "Apple Maps asked outside PlaceResolver (which applies the cache and the setting)"
grep -rnE "Location Services" $PH --include='*.swift' && bad "place lookup is not Location Services; don't call it that"
#    the search benchmark (Search/SearchEval.swift, scripts/search-eval) starts only from its launch argument, and it
#    and the search steps it shares with the screen (SearchPipeline.swift) only read Photos and the index: no favorite,
#    album, saved plan or index write; its only files are its own, in Documents/search-eval
grep -nE "PhotoActions|ConfirmedDelete|HumanDeleteConfirmation|deleteAssets|performChanges|PHAssetChangeRequest|isFavorite|remember\(|\.run\(|\.exec\(|INSERT|UPDATE |DELETE|setMeta|index\.append|saveQuality|markFailed|reset\(\)|tasteChanged|feedback|pairs" $PH/Search/SearchEval.swift $PH/Search/SearchPipeline.swift && bad "the search benchmark must only read Photos and the index"
grep -rn "SearchEval\.run(" $PH --include='*.swift' | grep -v "if let file = SearchEval.requestedFile { await SearchEval.run(file) }" && bad "the search benchmark may start only from its launch argument"
#    the taste features (Suggested Favorites, sets, This or That) only write esoji's own index rows: "Not this one",
#    thumbs and This or That's "Both are good" / "Neither is good" are feedback rows, picks are pairs rows, and deleting a saved set deletes only its name and its
#    feedback rows (Sets.delete), never a photo; their screens never change Photos themselves, and the dialog says so
grep -nE "DELETE FROM" Core/Sources/EsojiCore/Sets.swift | grep -v -e 'DELETE FROM feedback WHERE context = ?' -e 'DELETE FROM sets WHERE id = ?' && bad "Sets.swift may only delete a set's own rows"
grep -nE "DELETE FROM|UPDATE assets|DROP " Core/Sources/EsojiCore/Living.swift && bad "Living.swift (This or That, Not this one) may only add feedback and pairs rows"
grep -rnE "PhotoActions|ConfirmedDelete|PHAssetChangeRequest|performChanges|PHPhotoLibrary\.shared" $PH/Taste $PH/Views/Taste $PH/Index/LibraryIndex+Taste.swift && bad "the taste features must not change Photos (favoriting goes through the normal favorite action)"
grep -q "No photos are deleted" $PH/Views/RootView.swift || bad "deleting a saved set must say no photos are deleted"
#    Suggested Favorites' deck (Deck/, Views/Deck/: the swipe cards) favorites only through PhotoActions.setFavorite,
#    from a person's swipe or tap, and Undo unfavorites the same way; a pass is an index row (feedback), never a change
#    in Photos. It never reaches the delete path, and passing is not deleting: no delete/remove/trash wording, no bin
#    icon, no red, no destructive role anywhere in it
DK=$PH/Deck; DV=$PH/Views/Deck
grep -rnE "ConfirmedDelete|HumanDeleteConfirmation|DeletePlan|DeleteConfirmationDialog|askToMerge|CleanupModel|deleteAssets|performChanges|PHAssetChangeRequest|PHPhotoLibrary\.shared" $DK $DV && bad "the swipe deck must not reach the delete path or change Photos itself"
grep -rnoE "PhotoActions\.[A-Za-z]+" $DK $DV | grep -v ":PhotoActions.setFavorite$" && bad "the swipe deck may only favorite and unfavorite (PhotoActions.setFavorite)"
grep -rniE '"[^"]*(delet|remov|trash|bin)[^"]*"|\.red\b|role: \.destructive' $DK $DV && bad "the swipe deck must not say delete or remove, show a bin, use red or a destructive role (passing is not deleting)"
grep -qF 'Passing keeps the photo in your library' $PH/Views/Deck/SuggestedDeckScreen.swift && grep -qF 'still in your library' $PH/Deck/SuggestedDeck.swift || bad "the deck must say that passing keeps the photo in the library"
#    the deck's Moment screen (Deck/MomentModel.swift, Views/Deck/MomentScreen.swift: the rules above cover them by
#    folder) favorites through See All's heart; its Skip This Moment says the photos stay in the library and is only
#    "Not this one" rows in a lens context no lens is named after (never suggested again, nothing else ranks differently)
[[ -f $DV/MomentScreen.swift && -f $DK/MomentModel.swift ]] || bad "the Moment screen moved out of the deck's folders (the deck's rules must still cover it)"
grep -qF 'stay in your library' $DV/MomentScreen.swift || bad "Skip This Moment must say the photos stay in the library"
grep -qF 'static let skippedMomentContext = "lens:skipped-moment"' $PH/Index/LibraryIndex+Taste.swift && grep -qF 'index.reject(written, context: LibraryIndex.skippedMomentContext)' $DK/SuggestedDeck.swift || bad "Skip This Moment must write only \"Not this one\" rows (lens:skipped-moment)"
grep -nE '"skipped-moment"' Core/Sources/EsojiCore/Suggest.swift taste/src/taste/suggest.py && bad "a lens named skipped-moment would push look-alikes of skipped photos down"
#    Daily esoji (the phone's Morning esoji: Core's Digest.swift, Index/LibraryIndex+Digest.swift, Deck/DailyDeck.swift,
#    Views/Deck/DailyDeckScreen.swift; the deck rules above cover the last two by folder) only proposes, as section 9
#    holds the Mac's digests: making a digest reads the index and writes the digests table only (never a plan, a
#    feedback row, a favorite or Photos); the deck's swipes are the only writers (PhotoActions.setFavorite, and "hearts"
#    feedback rows through Feedback); preparing it after a run or at launch never touches Photos or the model
DG=Core/Sources/EsojiCore/Digest.swift; DX=$PH/Index/LibraryIndex+Digest.swift; DY=$DK/DailyDeck.swift; DZ=$DV/DailyDeckScreen.swift
[[ -f $DG && -f $DX && -f $DY && -f $DZ ]] || bad "Daily esoji's files moved (the digest and deck rules must still cover them)"
grep -nE "INSERT INTO (plans|feedback|assets|embeddings|journal|pairs|sets)|UPDATE (plans|assets|feedback)|DELETE FROM (plans|feedback|assets|embeddings)|Feedback\.|INTO feedback" $DG && bad "Core's Digest may only read the index and write the digests table"
grep -nE "PhotoActions|performChanges|PHAssetChangeRequest|PHPhotoLibrary|INSERT|UPDATE |DELETE|createPlan|plans" $DX && bad "LibraryIndex+Digest may only make digests (Digest) and write the deck's feedback through Feedback"
grep -nE "Feedback\.[a-zA-Z]+" -o $DX | grep -vE "Feedback\.(keep|reject|undoReject)$" && bad "Daily esoji's answers must be Feedback.keep / reject / undoReject rows"
grep -nE 'context: "[^"]*"' -o $DX | grep -v 'context: "hearts"' && bad "Daily esoji's answers must use the Mac's hearts plan context (\"hearts\")"
grep -nE "PhotoActions|performChanges|PHAssetChangeRequest" $PH/AppModel.swift && bad "preparing Daily esoji (AppModel's runs, launch) must never change Photos"
grep -nE "QueryEmbedder|TextVectors|embedder" $DG $DX && bad "Daily esoji must be made without the image model (a ranking over the index)"
grep -qF 'still in your library' $DY && grep -qF 'Passing keeps the photo in your library' $DZ || bad "Daily esoji's deck must say that passing keeps the photo in the library"
grep -nE "UNMutableNotificationContent|UNUserNotificationCenter|requestAuthorization\(options" -r $PH && bad "no notifications on the phone yet (Daily esoji has none; that needs the owner's decision and a permission prompt)"

#    the old index files are converted, never removed or rewritten (FlatIndex only reads them)
grep -nE "removeItem|write\(to|createFile|FileHandle\(forWriting" Core/Sources/EsojiCore/FlatIndex.swift | grep -v "removeDatabase\|removeItem(atPath: url.path + suffix)\|removeItem(atPath: temp.path + suffix)" && bad "FlatIndex.swift may only read the old index files"
grep -rnE "vectors\.f32|ids\.txt" $PH --include='*.swift' | grep -iE "remove|write|delete" && bad "the iPhone app must not remove or rewrite the old index files"

[[ $fail -eq 0 ]] && echo "safety check passed: only a person's mouse click in a confirmation dialog can delete photos; the assistant (Claude Code or Codex) only with consent for that provider, locked down; Apple Intelligence on this Mac only, through the same sandboxed tools; its tools sandboxed and answering with handles and aliases; claude and codex get a minimal environment; worker code runs from the signed app; digests only propose; esoji's only connection is the update check to api.github.com; the iPhone app favorites and adds to albums from a tap, hides only the photos a person confirms in Remove a Person, deletes only duplicates, similar shots and Remove a Person's ticked photos a person confirms with a tap in esoji's confirmation (then iOS asks too), and connects only for its model download and, with the person's setting on, Apple Maps lookups of a typed place name"
exit $fail
