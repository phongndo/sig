#+feature dynamic-literals
package main

import "../../src/api"
import "../../src/files"
import "../../src/mcp"
import bridge "../../src/monitor"
import "core:encoding/json"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:strconv"
import "core:strings"

HELP :: `Sig   programmable audio workstation

Usage   sig [--project DIR.sigproj] COMMAND [--json]

  new NAME|PATH                  Create a portable .sigproj directory
  sketch NAME|PATH               Start fresh with this project’s sounds and mix
  studio NAME|PATH [--style S]   Create a playable session (afterglow or hyperhouse)
  inspect [--pattern ID]         Show tracks, samples, clips or a page of notes
          [--offset N] [--limit N]                     (default 64, max 512)
  watch [--after N] [--after-id HEX] [--limit N] [--timeout-ms MS]
                                 Report the current or next committed revisions
  query tracks|patterns|clips|blends|notes|expression|samples|routes|effects|automation|presets|freezes|prints|tempos|meters|track_delays|articulations|cc_fanout|macros|plugin_slots|track_colors|track_groups|note_details
        [--fields LIST] [--search TEXT] [--parameter gain_db|pan|macro:ID]
        [--pattern ID] [--track ID] [--sample ID] [--start-tick N] [--end-tick N]
        [--min-key N] [--max-key N] [--min-velocity N] [--max-velocity N]
        [--offset N] [--limit N]
  plugin list [DIRECTORY]        List AU, VST3 and CLAP plugin descriptors
  plugin render-graph --output OUT.wav [--rate HZ]
                                 Render all persistent live VST3/CLAP slots with PDC
  rack save TRACK --output FILE.sigrack [--name NAME]
  rack load TRACK FILE.sigrack   Save or recall a portable track rack preset
  articulation set TRACK ID [--name TEXT] [--channel 0..16] [--keyswitch -1..127] [--delay MS]
  articulation remove TRACK ID   Manage per-track articulation & expression maps
  macro set ID [--name TEXT] [--track ID] [--value 0..1] [--bipolar]
  macro link MACRO --kind K [--track ID] [--target ID] [--param P] [--min A] [--max B] [--curve C]
  macro unlink MACRO --kind K [--track ID] [--target ID] [--param P]
  macro value ID 0..1 | macro remove ID
  slot insert ID --role instrument|effect --format vst3|clap --class ID [--track ID]
       [--name TEXT] [--module PATH] [--preset ID] [--bus N]
  slot param ID PARAM VALUE | slot bypass ID on|off | slot remove ID
  loopback reference FILE.wav | measure TAKE.wav [--channel 1|2] [--offset N]
  reference SOURCE DEST [--bpm BPM] [--linear]   Start with WAV, MP3 or FLAC
  template list | save NAME [--setup-only] | new NAME DEST
  config path | example | schema | show | check [FILE|-] | install FILE|- | export
  keys list [SEARCH] | set ID CHORD | clear ID | reset [ID]
  settings show | set KEY VALUE [KEY VALUE ...] | reset KEY...
  theme list | show [NAME] | use NAME | set FIELD '#rrggbb' | load FILE|- | reset
  workspace list | show [NAME] | use NAME | save NAME FILE|- | remove NAME | reset
  clap|vst3 inspect PLUGIN
            save-state PLUGIN --output FILE.sigstate [--set ID=VALUE,...]
            bounce PLUGIN [SOURCE.wav] --output OUT.wav [--set ID=VALUE,...]
                   [--notes KEY:VELOCITY:START_MS:DURATION_MS,... | --score FILE] [--rate HZ]
            bounce PLUGIN --project DIR.sigproj --track ID --expected-revision N
                   --output OUT.wav [--lane MIDI_SOUND_ID] [--in-mix] [--rate HZ] [--set ID=VALUE,...]
            All three accept [--plugin-id ID] and one trusted state source
              --state FILE | --project DIR.sigproj --preset ID [--expected-revision N]
            bounce PLUGIN --project DIR.sigproj --track ID --expected-revision N
                   --lane MIDI_SOUND_ID --preset LINKED_ID --freeze
            bounce PLUGIN --project DIR.sigproj --track ID --expected-revision N
                   --preset ID (--print-effect | --pre-insert --output OUT.wav) [--rate 48000]
  print bypass|enable|remove TRACK      Control an existing channel effect print
  lane bypass|enable|thaw TRACK SOUND   Control an existing instrument print
  au list | inspect MFR SUB | bounce MFR SUB SRC.wav --output DST.wav [--set K=V,...]
  track add ID [--name TEXT]     Add a mixer track
  track rename ID NAME           Keep ID and change the label
  track set-channel ID N         Set MIDI export channel 1..16 or 0 to clear
  track delay ID MS              Set native track delay (-500..+500 ms, auto bar-1 PDC)
  track color ID '#RRGGBB'|none  Set or clear custom track color
  track cc-fanout ID CC,CC,...   Auto-fan-out MIDI CCs across track articulation channels
  group set ID --name TEXT [--color '#RRGGBB'] [--tracks T1,T2] [--collapsed] | collapse ID on|off | remove ID
  mixer list | mute|solo TRACK on|off | set TRACK [--gain DB] [--pan PAN]
        output TRACK DEST|@master | send TRACK DEST [--gain DB] | remove-send TRACK DEST
        bus TRACK --id ID [--name NAME]
        outputs TRACK DEST[:DB],...   Replace main + parallel outputs with individual levels
  preset import FILE.sigstate --id ID [--name NAME] [--track ID] [--replace --expected-revision N]
         list | export ID --output FILE.sigstate | rename ID NAME | assign ID TRACK | detach ID | remove ID
  automation set TRACK gain_db|pan TICK:VALUE[:linear|step] ...
             splice TRACK PARAMETER --start-tick N --end-tick N [POINT ...]
             bypass TRACK PARAMETER on|off | remove TRACK PARAMETER
  effect list [TRACK|@master] | insert OWNER KIND --id ID [--asset IR] [--set K=V,...]
         set ID --set K=V,... | asset ID ASSET | bypass ID on|off | move ID INDEX | remove ID
  library list [--search TEXT] [--offset N] [--limit N]
          add FILE [--as REL] | save ID [--as REL] | use REL --id ID
  track remove ID                Remove an unused track
  meter N/D [--tick N]     Set the opening signature or start a new bar here
  meter list               Show signatures, one-based bars and exact ticks
  meter remove --tick N    Remove a signature change, preserving absolute ticks
  tempo BPM [--tick N]     Set base tempo or a change (20..400 BPM, up to 3 decimals)
  tempo list               Show tempo events and their exact frame at 48 kHz
  tempo remove --tick N    Remove a change, preserving the base tempo
  pattern create ID [--bars N] [--name TEXT]
  pattern rename ID NAME         Rename a shared pattern
  pattern resize ID --length N   Change length in ticks without deleting notes
  pattern clone SOURCE ID        Copy notes into a new pattern
  pattern remove ID              Remove an unused pattern
  audio import FILE --expected-revision N [--start-tick N | --start-frame N]
    [--track ID] [--name TEXT] [--id ID]  Add to a mixer track or create one.
    Frames use the source rate. Negative starts hide pre-roll.
  sound add ID --kind keys-v1|midi [--name TEXT]   Create a sample-free sound
  sound preset ID PRESET | sound detach ID        Link a MIDI sound to a saved preset or clear it
  sample import FILE.wav --id ID Copy a PCM WAV into the project
  sample score CLIP (--sample ID | --whole-pattern) --output FILE
  sample freeze CLIP FILE.wav (--sample ID | --whole-pattern) --id ID --expected-revision N
  sample loop ID START END       Sustain between WAV frames, 0 0 disables
  midi import FILE.mid (--sample ID | --instrument keys-v1|midi) [--tick N] [--muted] [--expression]
        [--source-track N] [--channel N] [--track ID] [--adopt-tempo] [--adopt-meter] [--dry-run]
  midi export --output FILE.mid [--notes-only] [--one-shot-ticks N]
  expression insert|update PATTERN ID --kind KIND --tick N --value N --phase before|attack|after
  expression remove PATTERN ID
  note insert PATTERN ID --sample ID --tick N [--key 60] [--velocity 127] [--duration TICKS]
  note update PATTERN ID --sample ID --tick N [--key 60] [--velocity 127] [--duration TICKS]
  note patch PATTERN ID [--sample ID] [--tick N] [--key N] [--velocity N] [--duration TICKS]
  note transform PATTERN MODE --ids ID,... [--amount N] [--end-tick N]
  note phrase PATTERN MODE --start-tick N --end-tick N [--amount N] [--sample ID]
        [--min-key N] [--max-key N] [--min-velocity N] [--max-velocity N]
  note duration PATTERN ID --duration TICKS  Zero restores one-shot playback
  note articulation PATTERN ID ARTICULATION  Assign/clear note articulation ("" clears)
  note detail PATTERN ID [--pan P] [--fine-pitch C] [--slide]  Per-note pan, cents & FL slide
  note remove PATTERN ID
  note replace-sample PATTERN SOURCE TARGET   Change a sound on every matching note
  clip create ID --track ID --tick N --length N [--pattern ID] [--name TEXT]
  clip duplicate SOURCE ID [--track ID] [--tick N | --offset N] [--linked | --pattern ID]
  clip resize ID --length N [--pattern ID]
  clip insert ID --track ID --pattern ID --tick N
  clip move ID --track ID --tick N
  clip comp WINNER --ids ID,ID,... --start-tick N --end-tick N [--from-take ID --crossfade-ms N]
  clip retrack ID --track ID    Keep exact timing, including sub-tick placement
  clip assign ID --pattern ID    Keep the clip's position and identity
  clip mute ID on|off            Silence one instance of a pattern
  clip remove ID
    --dry-run  --expected-revision N   Validate or guard clip edits
  arrangement repeat --start-tick N --end-tick N [--copies N]
  apply FILE|--stdin [--dry-run] Validate and apply one JSON transaction
  history                        List undo and redo snapshots, nearest first
  diff undo [N] | diff redo [N]  Compare current music with a retained snapshot
  diff --edits FILE.json         Inspect a proposed batch without saving it
    --offset N --limit N         Page through 1–128 changes (default 32)
    --expected-revision N        Pin history, diff, inspect or query to a revision
  undo | redo                    Travel one transaction, advancing revision
  render --output FILE.wav       Write a new stereo PCM16 file
    --from BAR --to BAR          Slice from one bar to another, excluding the end
                                 Use BAR[:BEAT[:TICK]] for exact positions
    --start-tick N --end-tick N  Alternative absolute tick range [start, end)
    --expected-revision N        Pin render, analysis or stems to a revision
    --edits FILE.json             Hear or measure a batch without saving it
    --listen-bus TRACK            Isolate one bus for render or analysis
    --solo-lanes TRACK/SAMPLE,... Hear selected sample lanes only
    --mute-lanes TRACK/SAMPLE,... Exclude selected sample lanes
  export stems --output DIR      Write one stereo WAV per track into a new directory
    --tap source|pre-master      Isolate sources (default) or print active master feeds
    [--rate HZ] [--from BAR --to BAR | --start-tick N --end-tick N]
  analyze peaks                  Measure peak, RMS and clipped frames
  analyze loudness               Measure integrated LUFS, window maxima and true peak (dBTP)
                                 Both accept --rate HZ (default 48000)
  fixture FILE.wav [--kind KIND] Generate pulse (default), kick, snare, hat,
                                 clap, shaker, sub, keys or pluck
  schema | capabilities          Discover available edits and features
  transport status|play|pause|stop|clear|seek TICK|loop START END
  transport click [on [DB]|off|level DB]  Read or set the metronome
            [--expected-revision N]  Control a live desktop session over local IPC
  mcp                            Serve MCP over stdin/stdout for one project
      [--allow-new] [--import-dir DIR] [--midi-dir DIR] [--library-dir DIR] [--transport]
  --version | --help

Run inside a .sigproj or specify --project. Edits save immediately.
Use IDs of 1..64 lowercase letters, digits, hyphens or underscores.
Time starts at tick zero. Each quarter note is 960 ticks. See meter list for bar boundaries.
Exit 0 success, 1 project/audio failure, 2 invalid input, 3 busy or stale, 4 watch timeout.
`

main :: proc() {
	arena: vm.Arena
	context.allocator = vm.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	code := run(os.args[1:])
	vm.arena_destroy(&arena)
	if code != 0 {os.exit(code)}
}

usage :: proc(machine: bool, message: string) -> int {
	if machine {
		data, _ := api.failure("usage", message)
		fmt.println(string(data))
	} else {
		fmt.eprintf("sig: %s\nTry 'sig --help'.\n", message)
	}
	return 2
}

run :: proc(args: []string) -> int {
	if len(args) == 1 && args[0] == "--worker-abi" {fmt.println(bridge.worker_abi()); return 0}
	if len(args) != 0 && args[0] == "_listen" {return listen_child(args[1:], .Track)}
	if len(args) != 0 && args[0] == "_listen_source" {return listen_child(args[1:], .Source)}
	if len(args) != 0 && args[0] == "_rehearse" {return listen_child(args[1:], .Song)}
	if len(args) != 0 && args[0] == "_instrument" {return instrument_child(args[1:])}
	machine := false
	for arg in args {
		if arg == "--" {break}
		if arg == "--json" {machine = true}
	}
	if code, handled := guide(args, machine); handled {return code}
	pos: [dynamic]string
	options := make(json.Object)
	root: string
	literal := false
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		if literal || !strings.has_prefix(a, "--") {
			append(&pos, a)
			continue
		}
		key := a[2:]
		if key in options {return usage(machine, fmt.aprintf("repeated option %s", a))}
		switch key {
		case "":
			literal = true
		case "json":
			continue
		case "help", "version":
			append(&pos, key)
		case "stdin",
		     "setup-only",
		     "replace",
		     "dry-run",
		     "allow-new",
		     "muted",
		     "expression",
		     "notes-only",
		     "linear",
		     "adopt-tempo",
		     "adopt-meter",
		     "transport",
		     "freeze",
		     "print-effect",
		     "pre-insert",
		     "in-mix",
		     "whole-pattern",
		     "linked",
		     "bipolar",
		     "collapsed",
		     "slide":
			options[key] = true
		case "project",
		     "after",
		     "after-id",
		     "timeout-ms",
		     "bpm",
		     "expect",
		     "library-dir",
		     "as",
		     "asset",
		     "plugin-id",
		     "preset",
		     "state",
		     "notes",
		     "score",
		     "import-dir",
		     "midi-dir",
		     "one-shot-ticks",
		     "expected-revision",
		     "kind",
		     "phase",
		     "value",
		     "style",
		     "fields",
		     "search",
		     "gain",
		     "pan",
		     "set",
		     "name",
		     "id",
		     "output",
		     "edits",
		     "tap",
		     "listen-bus",
		     "solo-lanes",
		     "mute-lanes",
		     "lane",
		     "track",
		     "parameter",
		     "pattern",
		     "sample",
		     "instrument",
		     "source-track",
		     "channel",
		     "ids",
		     "from-take",
		     "crossfade-ms",
		     "amount",
		     "min-key",
		     "max-key",
		     "min-velocity",
		     "max-velocity",
		     "offset",
		     "limit",
		     "rate",
		     "tick",
		     "length",
		     "from",
		     "to",
		     "start-tick",
		     "start-frame",
		     "end-tick",
		     "copies",
		     "bars",
		     "key",
		     "duration",
		     "velocity",
		     "delay",
		     "keyswitch",
		     "min",
		     "max",
		     "curve",
		     "role",
		     "format",
		     "class",
		     "module",
		     "bus",
		     "target",
		     "param",
		     "color",
		     "tracks",
		     "fine-pitch":
			i += 1
			if i >= len(args) ||
			   args[i] == "" ||
			   strings.has_prefix(
				   args[i],
				   "--",
			   ) {return usage(machine, fmt.aprintf("expected a value after %s", a))}
			v := args[i]
			switch key {
			case "project":
				if root != "" {return usage(machine, "multiple projects")}
				root = v
			case "offset",
			     "after",
			     "timeout-ms",
			     "limit",
			     "rate",
			     "tick",
			     "length",
			     "start-tick",
			     "start-frame",
			     "end-tick",
			     "copies",
			     "bars",
			     "source-track",
			     "channel",
			     "crossfade-ms",
			     "amount",
			     "min-key",
			     "max-key",
			     "min-velocity",
			     "max-velocity",
			     "key",
			     "velocity",
			     "duration",
			     "one-shot-ticks",
			     "expected-revision",
			     "keyswitch",
			     "bus":
				n, ok := strconv.parse_int(v, 10)
				if !ok ||
				   len(v) >
					   16 {return usage(machine, fmt.aprintf("expected an integer after %s", a))}
				options[key] = i64(n)
			case "value":
				if n, ok := strconv.parse_int(v, 10); ok && len(v) <= 16 {
					options[key] = i64(n)
				} else if f, fok := strconv.parse_f64(v); fok {
					options[key] = f
				} else {
					return usage(machine, fmt.aprintf("expected a number after %s", a))
				}
			case:
				options[key] = v
			}
		case:
			return usage(machine, fmt.aprintf("unknown option %s", a))
		}
	}
	if len(pos) == 0 {append(&pos, "help")}
	cmd := pos[0]
	n := len(pos)
	if cmd != "watch" && ("after" in options || "after-id" in options || "timeout-ms" in options) {
		return usage(machine, "--after, --after-id and --timeout-ms require watch")
	}
	if "lane" in options && (cmd != "clap" && cmd != "vst3" || "track" not_in options) {
		return usage(machine, "--lane requires a CLAP or VST3 bounce with --track")
	}
	if ("print-effect" in options || "pre-insert" in options) && cmd != "clap" && cmd != "vst3" {
		return usage(
			machine,
			"--print-effect and --pre-insert require a CLAP or VST3 effect bounce",
		)
	}
	if "freeze" in options &&
	   cmd != "clap" &&
	   cmd != "vst3" {return usage(machine, "--freeze requires a CLAP or VST3 instrument bounce")}
	if "in-mix" in options && (cmd != "clap" && cmd != "vst3" || "track" not_in options) {
		return usage(machine, "--in-mix requires a CLAP or VST3 bounce with --track")
	}
	from_take, crossfade := "from-take" in options, "crossfade-ms" in options
	if from_take != crossfade || from_take && (cmd != "clip" || n < 2 || pos[1] != "comp") {
		return usage(machine, "use --from-take and --crossfade-ms together with clip comp")
	}
	if cmd == "help" || cmd == "version" || cmd == "-h" {
		if n != 1 || len(options) != 0 {return usage(machine, "unexpected arguments")}
		if machine {
			data, _ := json.marshal(struct {
				ok:            bool,
				version, help: string,
			}{true, api.VERSION, HELP if cmd != "version" else ""})
			fmt.println(string(data))
		} else if cmd == "version" {fmt.printf("Sig %s\n", api.VERSION)} else {fmt.print(HELP)}
		return 0
	}
	if cmd == "config" {
		if root != "" {return usage(machine, "configuration belongs to the user, omit --project")}
		return config_command(pos[1:], options, machine)
	}
	if "expect" in options {return usage(machine, "--expect requires config install")}
	if cmd == "loopback" {
		if root != "" {return usage(machine, "loopback works on WAV files, omit --project")}
		return loopback_command(pos[1:], options, machine)
	}
	if cmd == "reference" {
		if root != "" {return usage(machine, "reference creates a new project, omit --project")}
		return reference_command(pos[1:], options, machine)
	}
	if "bpm" in options {return usage(machine, "--bpm requires reference")}
	if "linear" in options {return usage(machine, "--linear requires reference")}
	if cmd == "new" || cmd == "fixture" || cmd == "studio" {
		if root != "" ||
		   n != 2 ||
		   (cmd != "fixture" &&
				   !(cmd == "studio" && len(options) == 1 && "style" in options) &&
				   len(options) != 0) {return usage(machine, "specify just one destination path")}
		root = pos[1]
		if root == "" {return usage(machine, "empty path")}
		if cmd != "fixture" {
			if !strings.has_suffix(root, ".sigproj") {root = fmt.aprintf("%s.sigproj", root)}
			_, name := os.split_path(root)
			options["name"] = strings.trim_suffix(name, ".sigproj")
		}
	} else if root == "" &&
	   cmd != "schema" &&
	   cmd != "capabilities" &&
	   !(cmd == "plugin" && (n < 2 || pos[1] != "render-graph")) &&
	   cmd != "clap" &&
	   cmd != "vst3" &&
	   cmd != "keys" &&
	   cmd != "settings" &&
	   cmd != "theme" &&
	   cmd != "workspace" &&
	   !(cmd == "template" && (n == 1 || pos[1] != "save")) &&
	   !(cmd == "library" && (n == 1 || pos[1] == "list" || pos[1] == "add")) &&
	   cmd != "au" {
		if !os.exists(
			"project.json",
		) {return usage(machine, "supply --project DIR.sigproj or run inside a project")}
		root = "."
	}
	if cmd == "watch" {
		if n != 1 {return usage(machine, "unexpected arguments after watch")}
		return watch_command(root, options, machine)
	}
	if (cmd == "tempo" || cmd == "meter") && n == 2 && pos[1] == "list" {
		cmd, pos[1] = "query", ("tempos" if cmd == "tempo" else "meters")
	}
	sub := ""
	if n >= 2 {sub = pos[1]}
	method := cmd
	if flag, ok := options["setup-only"]; ok {
		if cmd != "template" {return usage(machine, "--setup-only requires template save")}
		options["setup_only"] = flag
		delete_key(&options, "setup-only")
	}
	if cmd == "template" {return template_command(pos[1:], options, root, machine)}
	if "tap" in options && cmd != "export" {return usage(machine, "--tap requires export stems")}
	offline := cmd == "render" || cmd == "analyze" || cmd == "export"
	reader := cmd == "history" || cmd == "diff" || cmd == "inspect" || cmd == "query"
	if rev, ok := options["expected-revision"];
	   (reader || offline || cmd == "audio" || cmd == "midi" || cmd == "undo" || cmd == "redo") &&
	   ok {
		options["expected_revision"] = rev
		delete_key(&options, "expected-revision")
	}
	if "from" in options || "to" in options {
		if !offline {
			return usage(machine, "--from and --to require render, analyze or export stems")
		}
		if "start-tick" in options || "end-tick" in options {
			return usage(machine, "choose either musical positions or absolute ticks")
		}
		if "from" not_in options || "to" not_in options {
			return usage(machine, "use --from BAR[:BEAT[:TICK]] and a later --to position")
		}
	}
	if "listen-bus" in options || "solo-lanes" in options || "mute-lanes" in options {
		if cmd != "render" &&
		   cmd != "analyze" {return usage(machine, "listening requires render or analyze")}
		listen := make(json.Object)
		if bus, ok := options["listen-bus"].(string); ok {
			listen["bus"] = bus
			delete_key(&options, "listen-bus")
		}
		for key in ([2]string{"solo-lanes", "mute-lanes"}) {
			if list, ok := options[key].(string); ok {
				rows: json.Array
				for entry in strings.split(list, ",") {
					slash := strings.index_byte(entry, '/')
					if slash <= 0 ||
					   slash + 1 >=
						   len(
							   entry,
						   ) {return usage(machine, "expected comma-separated TRACK/SAMPLE pairs")}
					append(
						&rows,
						json.Object{"track" = entry[:slash], "sample" = entry[slash + 1:]},
					)
				}
				listen[strings.trim_suffix(key, "-lanes")] = rows
				delete_key(&options, key)
			}
		}
		options["listen"] = listen
	}
	if path, ok := options["edits"].(string); ok {
		if cmd != "render" && cmd != "analyze" && cmd != "diff" {
			return usage(machine, "--edits requires diff, render or analyze")
		}
		raw, err := files.read(path, 2 << 20)
		if err != "" {return usage(machine, err)}
		proposal, why := api.parse_object(raw)
		if why != "" {return usage(machine, why)}
		options["edits"] = proposal
	}
	aliases := [?][2]string {
		{"from-take", "from_take"},
		{"crossfade-ms", "crossfade_ms"},
		{"start-tick", "start_tick"},
		{"end-tick", "end_tick"},
		{"min-key", "min_key"},
		{"max-key", "max_key"},
		{"min-velocity", "min_velocity"},
		{"max-velocity", "max_velocity"},
	}
	for pair in aliases {
		if value, ok := options[pair[0]]; ok {
			options[pair[1]] = value
			delete_key(&options, pair[0])
		}
	}
	switch cmd {
	case "new", "fixture", "studio":
	case "mcp":
		grants := api.Grants {
			allow_new = "allow-new" in options,
			transport = "transport" in options,
		}
		delete_key(&options, "transport")
		grants.library_dir, _ = options["library-dir"].(string)
		delete_key(&options, "library-dir")
		if grants.library_dir != "" && !files.real_dir(grants.library_dir) {
			return usage(machine, "--library-dir requires a local directory")
		}
		grants.midi_dir, _ = options["midi-dir"].(string)
		delete_key(&options, "midi-dir")
		if grants.midi_dir != "" &&
		   !files.real_dir(
				   grants.midi_dir,
			   ) {return usage(machine, "--midi-dir requires a local directory")}
		grants.import_dir, _ = options["import-dir"].(string)
		delete_key(&options, "import-dir")
		delete_key(&options, "allow-new")
		if grants.allow_new && !strings.has_suffix(root, ".sigproj") {
			return usage(machine, "--allow-new requires --project PATH.sigproj")
		}
		if grants.import_dir != "" && !files.real_dir(grants.import_dir) {
			return usage(machine, "--import-dir requires a local directory")
		}
		if n != 1 ||
		   len(options) > 0 ||
		   machine {return usage(machine, "use sig mcp --project DIR")}
		mcp.serve(root, grants)
		return 0
	case "schema", "capabilities", "undo", "redo", "inspect", "render":
		if n != 1 {return usage(machine, "unexpected positional argument")}
	case "keys", "settings", "theme", "workspace":
		if root != "" ||
		   len(options) > 0 {return usage(machine, "unexpected project or option for preferences")}
		if cmd == "keys" {return keys_command(pos[1:], machine)}
		if cmd == "settings" {return settings_command(pos[1:], machine)}
		if cmd == "theme" {return theme_command(pos[1:], machine)}
		return workspace_command(pos[1:], machine)
	case "library":
		return library_command(pos[1:], options, root, machine)
	case "preset":
		return preset_command(pos[1:], options, root, machine)
	case "automation":
		return automation_command(pos[1:], options, root, machine)
	case "effect":
		return effect_command(pos[1:], options, root, machine)
	case "rack":
		return rack_command(pos[1:], options, root, machine)
	case "articulation":
		return articulation_command(pos[1:], options, root, machine)
	case "macro":
		return macro_command(pos[1:], options, root, machine)
	case "slot":
		return slot_command(pos[1:], options, root, machine)
	case "group":
		return group_command(pos[1:], options, root, machine)
	case "plugin":
		if n >= 2 && pos[1] == "render-graph" {
			if n !=
			   2 {return usage(machine, "use sig plugin render-graph --output OUT.wav [--rate HZ]")}
			return plugin_render_graph(options, root, machine)
		}
		if root != "" ||
		   len(options) > 0 {return usage(machine, "use sig plugin list [DIRECTORY]")}
		return plugin_list(pos[1:], machine)
	case "clap", "vst3":
		return plugin_command(cmd, pos[1:], options, root, machine)
	case "au":
		if root != "" {return usage(machine, "--project is not used with sig au")}
		return au_command(pos[1:], options, machine)
	case "transport":
		expected: Maybe(int)
		if rev, ok := options["expected-revision"].(i64); ok {
			expected = int(rev)
			delete_key(&options, "expected-revision")
		}
		if len(options) > 0 {return usage(machine, "unexpected option for transport")}
		return transport_command(root, pos[1:], machine, expected)
	case "history":
		if n != 1 {return usage(machine, "use sig history")}
		method = "history_list"
	case "diff":
		if "edits" in options {
			if n != 1 {return usage(machine, "choose either --edits or one undo/redo distance")}
		} else {
			if n > 3 || (sub != "undo" && sub != "redo") {
				return usage(machine, "use sig diff undo [N], diff redo [N] or diff --edits FILE")
			}
			steps := 1
			if n == 3 {
				value, ok := strconv.parse_int(pos[2], 10)
				if !ok ||
				   value < 1 ||
				   len(pos[2]) >
					   16 {return usage(machine, "expected a positive snapshot distance")}
				steps = value
			}
			options[sub] = i64(steps)
		}
	case "query":
		if err := prepare_query(pos[:], &options); err != "" {return usage(machine, err)}
	case "export":
		if sub != "stems" || n != 2 || !("output" in options) {
			return usage(
				machine,
				"use sig export stems --output DIR [--tap source|pre-master] [--rate HZ] [--from BAR --to BAR | --start-tick N --end-tick N]",
			)
		}
		method = "stems"
	case "analyze":
		if n != 2 || sub != "peaks" && sub != "loudness" {
			return usage(machine, "use sig analyze peaks or sig analyze loudness")
		}
		if sub == "loudness" {method = "loudness"}
	case "apply":
		stdin := "stdin" in options
		if "dry-run" in options {method = "validate"}
		delete_key(&options, "stdin")
		delete_key(&options, "dry-run")
		if len(options) > 0 ||
		   stdin && n != 1 ||
		   !stdin && n != 2 {return usage(machine, "use sig apply FILE or sig apply --stdin")}
		data: []byte
		err: string
		if stdin {
			buf := make([]byte, (2 << 20) + 1)
			read := 0
			for read < len(buf) {
				count, e := os.read(os.stdin, buf[read:])
				read += count
				if e == .EOF {break}
				if e != nil {return usage(machine, "cannot read stdin")}
				if count == 0 {break}
			}
			data = buf[:read]
		} else {
			data, err = files.read(sub, 2 << 20)
			if err != "" {return usage(machine, err)}
		}
		return execute(root, method, data, machine)
	case "audio":
		if n != 3 || sub != "import" || "expected_revision" not_in options {
			return usage(
				machine,
				"use sig audio import FILE --expected-revision N [--start-tick N | --start-frame N] [--track ID] [--id ID] [--name TEXT]",
			)
		}
		method = "audio_import"
		options["path"] = pos[2]
		if value, ok := options["start-frame"]; ok {
			options["start_frame"] = value
			delete_key(&options, "start-frame")
		}
	case "midi":
		if sub == "import" && n == 3 {
			method = "midi_import"
			options["path"] = pos[2]
			if source, ok := options["source-track"]; ok {
				options["source_track"] = source
				delete_key(&options, "source-track")
			}
			for pair in ([3][2]string{{"adopt-tempo", "adopt_tempo"}, {"adopt-meter", "adopt_meter"}, {"dry-run", "dry_run"}}) {
				key := pair[0]
				if key in options {
					options[pair[1]] = true
					delete_key(&options, key)
				}
			}
		} else if sub == "export" && n == 2 {
			method = "midi_export"
			if "notes-only" in options {
				options["notes_only"] = true
				delete_key(&options, "notes-only")
			}
			if duration, ok := options["one-shot-ticks"]; ok {
				options["one_shot_ticks"] = duration
				delete_key(&options, "one-shot-ticks")
			}
		} else {return usage(
				machine,
				"use sig midi import FILE (--sample ID | --instrument keys-v1|midi) [--muted] or sig midi export --output FILE [--notes-only]",
			)}
	case "sample":
		if sub == "score" || sub == "freeze" {
			if ("sample" in options) == ("whole-pattern" in options) {
				return usage(machine, "choose either --sample ID or --whole-pattern")
			}
			if "whole-pattern" in options {
				delete_key(&options, "whole-pattern")
				options["whole_pattern"] = true
			}
			if rev, ok := options["expected-revision"].(i64); ok {
				options["expected_revision"] = rev
				delete_key(&options, "expected-revision")
			}
			if sub == "score" {
				if n != 3 ||
				   "output" not_in
					   options {return usage(machine, "use sig sample score CLIP --output FILE")}
				method = "clip_score"
			} else {
				if n != 4 || "id" not_in options || "expected_revision" not_in options {
					return usage(
						machine,
						"use sig sample freeze CLIP FILE.wav --id ID --expected-revision N",
					)
				}
				method = "clip_freeze"
				options["path"] = pos[3]
			}
			options["clip"] = pos[2]
			break
		}
		if sub == "loop" {
			if n != 5 ||
			   len(options) > 0 {return usage(machine, "use sig sample loop ID START END")}
			first, ok := strconv.parse_int(pos[3], 10)
			last, valid := strconv.parse_int(pos[4], 10)
			if !ok ||
			   !valid ||
			   len(pos[3]) > 16 ||
			   len(pos[4]) > 16 {return usage(machine, "expected source frame integers")}
			method = "apply"
			options = json.Object {
				"version"  = i64(1),
				"commands" = json.Array {
					json.Object {
						"op" = "sample.loop",
						"sample" = pos[2],
						"loop_start" = i64(first),
						"loop_end" = i64(last),
					},
				},
			}
			break
		}
		if n != 3 ||
		   sub != "import" ||
		   !("id" in options) {return usage(machine, "use sig sample import FILE --id ID")}
		method = "import"
		options["path"] = pos[2]
	case "sketch":
		if n != 2 ||
		   len(options) > 0 {return usage(machine, "use sig --project SOURCE sketch DESTINATION")}
		target := pos[1]
		if !strings.has_suffix(target, ".sigproj") {target = fmt.aprintf("%s.sigproj", target)}
		_, name := os.split_path(target)
		options["name"] = strings.trim_suffix(name, ".sigproj")
		options["destination"] = target
	case "mixer":
		if sub == "outputs" {return mixer_outputs(pos[1:], options, root, machine)}
		return mixer_command(pos[1:], options, root, machine)
	case "arrangement":
		if n != 2 ||
		   sub !=
			   "repeat" {return usage(machine, "use sig arrangement repeat --start-tick N --end-tick N [--copies N]")}
		if "copies" not_in options {options["copies"] = i64(1)}
		options["op"] = "arrangement.repeat"
		method = "apply"
		options = json.Object {
			"version"  = i64(1),
			"commands" = json.Array{options},
		}
	case "meter", "tempo":
		batch := edit_batch(&options)
		tick, at_tick := options["tick"]
		delete_key(&options, "tick")
		if n != 2 || len(options) != 0 {
			return usage(
				machine,
				"use sig meter 7/8 [--tick N], sig tempo 120.5 [--tick N], or remove --tick N",
			)
		}
		if sub == "remove" {
			if !at_tick {return usage(machine, "supply --tick N for the change to remove")}
			options = json.Object {
				"op"   = "meter.remove" if cmd == "meter" else "tempo.remove",
				"tick" = tick,
			}
		} else if cmd == "meter" {
			a, b, ok := parse_meter(sub)
			if !ok {return usage(machine, "use sig meter N/D, for example sig meter 7/8")}
			options = json.Object {
				"op"          = "project.meter",
				"numerator"   = i64(a),
				"denominator" = i64(b),
			}
		} else {
			milli := api.parse_tempo_milli(sub)
			if milli ==
			   0 {return usage(machine, "expected 20..400 BPM with up to 3 decimal places")}
			options = json.Object {
				"op"          = "project.tempo",
				"tempo_milli" = i64(milli),
			}
		}
		if sub != "remove" && at_tick && tick.(i64) != 0 {
			options["op"] = "meter.set" if cmd == "meter" else "tempo.set"
			options["tick"] = tick
		}
		batch["commands"] = json.Array{options}
		options, method = batch, "apply"
	case "track", "pattern", "note", "clip", "sound", "expression", "lane", "print":
		if n < 3 || "id" in options {return usage(machine, "expected an action and positional ID")}
		batch := edit_batch(&options)
		id := pos[2]
		options["id"] = id
		op := fmt.aprintf("%s.%s", cmd, sub)
		switch op {
		case "track.add", "sound.add", "pattern.create":
			if n != 3 {return usage(machine, "one ID required")}
			if !("name" in options) {options["name"] = id}
			if cmd == "pattern" {
				if "bars" not_in options {options["bars"] = i64(1)}
			} else {
				op = fmt.aprintf("%s.create", cmd)
			}
		case "print.bypass", "print.enable", "print.remove":
			if len(options) != 1 ||
			   n != 3 {return usage(machine, "use sig print bypass|enable|remove TRACK")}
			options = json.Object {
				"track" = id,
			}
			if sub != "remove" {
				op = "print.bypass"
				options["value"] = sub == "bypass"
			}
		case "lane.bypass", "lane.enable", "lane.thaw":
			if len(options) != 1 ||
			   n != 4 {return usage(machine, "use sig lane bypass|enable|thaw TRACK SOUND")}
			options = json.Object {
				"track"  = id,
				"sample" = pos[3],
			}
			if sub != "thaw" {
				op = "lane.bypass"
				options["bypassed"] = sub == "bypass"
			}
		case "sound.preset", "sound.detach":
			if len(options) != 1 ||
			   (sub == "preset" && (n != 4 || pos[3] == "")) ||
			   (sub == "detach" && n != 3) {
				return usage(machine, "use sig sound preset ID PRESET or sig sound detach ID")
			}
			op = "sound.preset"
			options = json.Object {
				"sample" = id,
				"preset" = pos[3] if sub == "preset" else "",
			}
		case "track.set-channel":
			if n != 4 ||
			   "channel" in options {return usage(machine, "use sig track set-channel ID 0..16")}
			channel, ok := strconv.parse_int(pos[3], 10)
			if !ok || len(pos[3]) > 16 {return usage(machine, "expected a MIDI channel number")}
			op = "track.midi_channel"
			options["channel"] = i64(channel)
		case "track.delay":
			if n != 4 {return usage(machine, "use sig track delay ID MS (-500..+500)")}
			ms, ok := strconv.parse_f64(pos[3])
			if !ok {return usage(machine, "expected numeric delay in milliseconds")}
			options["delay_ms"] = ms
		case "track.color":
			if n != 4 {return usage(machine, "use sig track color ID '#RRGGBB'|none")}
			options["color"] = "" if pos[3] == "none" || pos[3] == "-" else pos[3]
		case "track.cc-fanout":
			if n != 4 {return usage(machine, "use sig track cc-fanout ID CC,CC,... (or none)")}
			op = "track.cc_fanout"
			ccs := make(json.Array)
			if pos[3] != "" && pos[3] != "none" && pos[3] != "-" {
				for part in strings.split(pos[3], ",") {
					cc, ok := strconv.parse_int(part, 10)
					if !ok || cc < 0 || cc > 127 {
						return usage(machine, "expected comma-separated MIDI CC numbers 0..127")
					}
					append(&ccs, i64(cc))
				}
			}
			options["ccs"] = ccs
		case "track.rename", "pattern.rename", "pattern.clone":
			if n != 4 ||
			   "name" in options {return usage(machine, "expected source ID and destination")}
			options["name"] = pos[3]
			if op == "pattern.clone" {options["source"] = id; options["id"] = pos[3]}
		case "clip.duplicate":
			if n != 4 {return usage(machine, "use sig clip duplicate SOURCE ID")}
			options["source"], options["id"] = id, pos[3]
		case "clip.comp":
			if n != 3 || "start_tick" not_in options || "end_tick" not_in options {
				return usage(
					machine,
					"use sig clip comp WINNER --ids ID,ID,... --start-tick N --end-tick N [--from-take ID --crossfade-ms N]",
				)
			}
			if !edit_ids(&options, 2, 32) {
				return usage(
					machine,
					"expected --ids with 2..32 comma-separated clip IDs including the winner",
				)
			}
		case "clip.mute":
			if n != 4 ||
			   (pos[3] != "on" &&
					   pos[3] != "off") {return usage(machine, "use sig clip mute ID on|off")}
			options["value"] = pos[3] == "on"
		case "pattern.remove",
		     "pattern.resize",
		     "track.remove",
		     "clip.create",
		     "clip.resize",
		     "clip.insert",
		     "clip.move",
		     "clip.retrack",
		     "clip.assign",
		     "clip.remove":
			if n != 3 {return usage(machine, "one ID required")}
		case "note.replace-sample":
			if n != 5 ||
			   len(options) !=
				   1 {return usage(machine, "expected pattern, source sample and target sample IDs")}
			op = "note.replace_sample"
			options = json.Object {
				"pattern" = id,
				"source"  = pos[3],
				"sample"  = pos[4],
			}
		case "note.transform", "note.phrase":
			if n != 4 || "pattern" in options {return usage(machine, "expected pattern and mode")}
			delete_key(&options, "id")
			options["pattern"], options["mode"] = pos[2], pos[3]
			if (pos[3] == "legato" || pos[3] == "reverse") && "amount" not_in options {
				options["amount"] = i64(0)
			}
			if op == "note.transform" && !edit_ids(&options, 1, 4096) {
				return usage(machine, "expected --ids with 1..4096 comma-separated note IDs")
			}
		case "expression.insert", "expression.update", "expression.remove":
			if n != 4 ||
			   "pattern" in options {return usage(machine, "expected pattern and expression IDs")}
			options["pattern"], options["id"] = id, pos[3]
		case "note.articulation":
			if n != 5 || "pattern" in options {
				return usage(machine, "use sig note articulation PATTERN NOTE_ID ARTICULATION_ID")
			}
			options["pattern"], options["id"] = id, pos[3]
			options["articulation"] = "" if pos[4] == "none" || pos[4] == "-" else pos[4]
		case "note.detail":
			if n != 4 || "pattern" in options {
				return usage(
					machine,
					"use sig note detail PATTERN NOTE_ID [--pan -1..1] [--fine-pitch -1200..1200] [--slide]",
				)
			}
			options["pattern"], options["id"] = id, pos[3]
			pan_v := 0.0
			if raw, ok := options["pan"].(string); ok {
				parsed, pok := strconv.parse_f64(raw)
				if !pok {return usage(machine, "expected numeric --pan -1..1")}
				pan_v = parsed
			}
			options["pan"] = pan_v
			pitch_v := 0.0
			if raw, ok := options["fine-pitch"].(string); ok {
				parsed, pok := strconv.parse_f64(raw)
				if !pok {return usage(machine, "expected numeric --fine-pitch -1200..1200")}
				pitch_v = parsed
				delete_key(&options, "fine-pitch")
			}
			options["fine_pitch"] = pitch_v
			if "slide" not_in options {options["slide"] = false}
		case "note.insert", "note.update", "note.patch", "note.remove", "note.duration":
			if n != 4 ||
			   "pattern" in options {return usage(machine, "expected pattern and note IDs")}
			options["pattern"], options["id"] = id, pos[3]
			if sub == "insert" || sub == "update" {
				if !("key" in options) {options["key"] = i64(60)}
				if !("velocity" in options) {options["velocity"] = i64(127)}
			}
		case:
			return usage(machine, "unknown edit action")
		}
		options["op"] = op
		method = "apply"
		batch["commands"] = json.Array{options}
		options = batch
	case:
		return usage(machine, "unknown command")
	}
	return execute_options(root, method, options, machine)
}

// Parse notation only. The session owns the supported musical range.
parse_meter :: proc(value: string) -> (int, int, bool) {
	if len(value) < 3 || len(value) > 5 {return 0, 0, false}
	n, d := 0, 0
	second := false
	for ch in value {
		if ch == '/' && !second && n > 0 {second = true; continue}
		if ch < '0' || ch > '9' {return 0, 0, false}
		if second {d = d * 10 + int(ch - '0')} else {n = n * 10 + int(ch - '0')}
	}
	return n, d, second && d > 0
}

// Count before splitting. The session checks identity and uniqueness.
edit_ids :: proc(opts: ^json.Object, minimum, maximum: int) -> bool {
	raw, ok := opts^["ids"].(string)
	if !ok {return false}
	count := strings.count(raw, ",") + 1
	if count < minimum || count > maximum {return false}
	ids := make(json.Array, 0, count)
	for entry in strings.split(raw, ",") {append(&ids, entry)}
	opts^["ids"] = ids
	return true
}

// Move transaction flags out of the individual command before strict decoding.
edit_batch :: proc(opts: ^json.Object) -> json.Object {
	batch := json.Object {
		"version" = i64(1),
	}
	if rev, ok := opts^["expected-revision"]; ok {
		batch["expected_revision"] = rev
		delete_key(opts, "expected-revision")
	}
	if "dry-run" in opts^ {
		batch["dry_run"] = true
		delete_key(opts, "dry-run")
	}
	return batch
}

execute_options :: proc(root, method: string, options: json.Object, machine: bool) -> int {
	encoded, err := json.unparse(options)
	if err != nil {return usage(machine, "cannot encode arguments")}
	return execute(root, method, transmute([]byte)encoded, machine)
}

execute :: proc(root, method: string, args: []byte, machine: bool) -> int {
	data, ok := api.call(root, method, args, "cli")
	return show_response(method, data, ok, machine)
}

show_response :: proc(method: string, data: []byte, ok, machine: bool) -> int {
	if machine {fmt.println(string(data))}
	if machine && ok {return 0}
	response, err := json.parse(data, .JSON, true)
	if err != nil {return 1}
	obj := response.(json.Object)
	if !ok {
		problem := obj["error"].(json.Object)
		if !machine {fmt.eprintf("sig: %s\n", problem["message"].(string))}
		switch problem["code"].(string) {
		case "conflict", "busy":
			return 3
		case "invalid":
			return 2
		}
		return 1
	}
	switch method {
	case "new", "fixture", "studio", "sketch":
		fmt.printf("Created %s\n", obj["path"].(string))
	case "library_list":
		show_library(obj)
	case "library_save", "library_add":
		fmt.printf("Saved %q to the library · %v bytes\n", obj["path"].(string), obj["bytes"])
	case "track_print":
		fmt.printf(
			"Printed %s with %s · %d frames at 48 kHz · revision %d\n",
			obj["track"].(string),
			obj["preset"].(string),
			obj["frames"].(i64),
			obj["revision"].(i64),
		)
	case "lane_freeze":
		fmt.printf(
			"Frozen %s/%s · %d frames at 48 kHz · revision %d\n",
			obj["track"].(string),
			obj["sample"].(string),
			obj["frames"].(i64),
			obj["revision"].(i64),
		)
	case "clip_score", "preset_export", "rack_save":
		fmt.printf("Wrote %s · revision %d\n", obj["output"].(string), obj["revision"].(i64))
	case "undo",
	     "redo",
	     "apply",
	     "import",
	     "validate",
	     "library_use",
	     "clip_freeze",
	     "preset_import",
	     "rack_load":
		dry, _ := obj["dry_run"].(bool)
		fmt.printf(
			"%s · %d command(s) · revision %d\n",
			"Validated only" if dry else "Saved",
			obj["commands"].(i64),
			obj["revision"].(i64),
		)
	case "midi_export":
		fmt.printf(
			"Wrote %s · %d bytes · %d overlapping notes resolved\n",
			obj["output"].(string),
			obj["bytes"].(i64),
			obj["overlaps"].(i64),
		)
		if n, present := obj["skipped_audio_clips"].(i64); present {
			fmt.printf("Skipped audio clips · %d\n", n)
		}
	case "stems":
		fmt.printf(
			"Wrote %s · %d tracks · %d frames · %d Hz\n",
			obj["output"].(string),
			obj["tracks"].(i64),
			obj["frames"].(i64),
			obj["rate"].(i64),
		)
		if manifest, present := obj["manifest"].(string); present {
			fmt.printf(
				"Pre-master · %d omitted · %s\n",
				len(obj["omitted"].(json.Array)),
				manifest,
			)
			if n := obj["sum_clipped_frames"].(i64); n > 0 {
				fmt.printf(
					"Sum exceeds unity in %d frames · peak %.6f\n",
					n,
					obj["sum_peak"].(f64),
				)
			}
			for entry in obj["feeds"].(json.Array) {
				feed := entry.(json.Object)
				if n := feed["clipped_frames"].(i64); n > 0 {
					fmt.printf("Warning · %s · %d clipped frames\n", feed["file"].(string), n)
				}
			}
		}
	case "audio_import":
		fmt.printf(
			"Imported %s on %s at frame %d (tick %d) · %d frames at %d Hz · revision %d\n",
			obj["clip"].(string),
			obj["track"].(string),
			obj["start_frame"].(i64),
			obj["start_tick"].(i64),
			obj["frames"].(i64) - obj["source_start"].(i64),
			obj["rate"].(i64),
			obj["revision"].(i64),
		)
	case "midi_import":
		notes, parts := obj["notes"].(i64), obj["tracks"].(i64)
		fmt.printf(
			"%s · %d %s · %d %s · revision %d\n",
			"Validated" if obj["dry_run"].(bool) else "Imported",
			notes,
			"note" if notes == 1 else "notes",
			parts,
			"part" if parts == 1 else "parts",
			obj["revision"].(i64),
		)
		if count, preserved := obj["expression_events"].(i64); preserved {
			fmt.printf("Expression   %d events · key releases preserved for MIDI export\n", count)
		}
		if id, made := obj["sample"].(string); made {fmt.printf("Sound ID   %s\n", id)}
		for part in obj["parts"].(json.Array) {
			row := part.(json.Object)
			count := row["notes"].(i64)
			fmt.printf(
				"  T%d Ch%d · %d %s · track %s · clip %s · %s\n",
				row["source_track"].(i64),
				row["channel"].(i64),
				count,
				"note" if count == 1 else "notes",
				row["track"].(string),
				row["clip"].(string),
				row["name"].(string),
			)
			if row["channel_mismatch"].(bool) {
				fmt.printf(
					"    Kept destination MIDI export channel %d\n",
					row["export_channel"].(i64),
				)
			}
		}
	case "render", "analyze", "loudness":
		if audition, _ := obj["audition"].(bool); audition {
			fmt.printf("Audition · revision %v unchanged\n", obj["revision"])
		}
		if method == "loudness" {
			fmt.printf(
				"Integrated %s · Momentary max %s · Short-term max %s · True peak %s\n",
				level_text(obj["integrated_lufs"], "LUFS"),
				level_text(obj["momentary_max_lufs"], "LUFS"),
				level_text(obj["short_term_max_lufs"], "LUFS"),
				level_text(obj["true_peak_dbtp"], "dBTP"),
			)
		}
		if method == "render" {fmt.printf("Wrote %s\n", obj["output"].(string))}
		fmt.printf(
			"%v frames · %v Hz · peak %v · RMS %v · %v clipped frames\n",
			obj["frames"],
			obj["rate"],
			obj["peak"],
			obj["rms"],
			obj["clipped_frames"],
		)
	case "inspect":
		show_project(obj, data)
	case "query":
		show_query(obj)
	case "history_list":
		show_history(obj)
	case "diff":
		show_diff(obj)
	case:
		pretty, _ := json.unparse(response, {pretty = true, sort_maps_by_key = true})
		fmt.println(pretty)
	}
	return 0
}

show_project :: proc(obj: json.Object, data: []byte) {
	if "pattern" in obj {
		fmt.printf(
			"Pattern %s · revision %d · Notes %d (offset %d)\n",
			obj["pattern"].(string),
			obj["revision"].(i64),
			obj["total"].(i64),
			obj["offset"].(i64),
		)
		fmt.printf(
			"  %-18s %10s %5s %5s %8s  %s\n",
			"ID",
			"TICK",
			"KEY",
			"VEL",
			"DURATION",
			"SAMPLE",
		)
		for value in obj["notes"].(json.Array) {
			row := value.(json.Object)
			fmt.printf(
				"  %-18s %10d %5d %5d %8d  %s\n",
				row["id"].(string),
				row["tick"].(i64),
				row["key"].(i64),
				row["velocity"].(i64),
				row["duration"].(i64),
				row["sample"].(string),
			)
		}
		return
	}
	overview: api.Overview
	if json.unmarshal(data, &overview, .JSON) != nil {fmt.println(string(data)); return}
	fmt.printf(
		"%s · revision %d · %.3f BPM · %d/%d\n",
		overview.name,
		overview.revision,
		f64(overview.tempo_milli) / 1000,
		overview.meter.numerator,
		overview.meter.denominator,
	)
	if overview.meter_changes > 0 {
		word := "change" if overview.meter_changes == 1 else "changes"
		fmt.printf("Time signatures · %d %s · sig meter list\n", overview.meter_changes, word)
	}
	if overview.tempo_changes > 0 {
		word := "change" if overview.tempo_changes == 1 else "changes"
		fmt.printf("Tempo map · %d %s · sig tempo list\n", overview.tempo_changes, word)
	}
	fmt.printf(
		"Tracks %d · Patterns %d · Samples %d · Clips %d\n",
		len(overview.tracks),
		len(overview.patterns),
		len(overview.samples),
		overview.clip_count,
	)
	for t in overview.tracks {
		fmt.printf(
			"  track    %-18s %6.1f dB    pan %5.2f    %s%s%s\n",
			t.id,
			t.gain_db,
			t.pan,
			t.name,
			"   MUTE" if t.muted else "",
			"   SOLO" if t.solo else "",
		)
	}
	for lane in overview.automation {
		fmt.printf(
			"  curve    %-18s %-7s  %d points  ticks %d..%d%s\n",
			lane.track,
			lane.parameter,
			lane.points,
			lane.first_tick,
			lane.last_tick,
			"   BYPASS" if lane.bypassed else "",
		)
	}
	for pat in overview.patterns {
		fmt.printf(
			"  pattern  %-18s %6d ticks  notes %d    %s\n",
			pat.id,
			pat.length,
			pat.notes,
			pat.name,
		)
	}
	for sample in overview.samples {
		kind := sample.kind if sample.kind != "" else "sample"
		label := fmt.tprintf("  (preset %s)", sample.preset) if sample.preset != "" else ""
		fmt.printf("  %-8s %-18s %s%s\n", kind, sample.id, sample.name, label)
	}
	for clip in overview.clips {
		fmt.printf(
			"  clip     %-18s tick %d    %s on %s%s\n",
			clip.id,
			clip.tick,
			clip.pattern,
			clip.track,
			"  (muted)" if clip.muted else "",
		)
	}
	for b in overview.blends {
		fmt.printf(
			"  blend    %s → %s   ticks [%d,%d)   %d ms per edge\n",
			b.from,
			b.to,
			b.start_tick,
			b.end_tick,
			b.milliseconds,
		)
	}
	for p in overview.plugin_presets {
		on := p.track if p.track != "" else "unassigned"
		fmt.printf("  preset   %-18s %-5s %-18s %s\n", p.id, p.format, on, p.name)
	}
	for f in overview.freezes {
		fmt.printf(
			"  frozen   %s/%s · %s · %.2f s%s\n",
			f.track,
			f.sample,
			f.state,
			f64(f.frames) / api.LANE_RATE,
			" · WAV missing or changed" if f.missing else "",
		)
	}
	for effect in overview.prints {
		fmt.printf(
			"  print    %s with %s · %s · %.2f s\n",
			effect.track,
			effect.preset,
			effect.state,
			f64(effect.frames) / api.LANE_RATE,
		)
	}
	for id in overview.missing_presets {fmt.printf("  missing  preset %s\n", id)}
	for id in overview.missing {fmt.printf("  missing  assets/%s.wav\n", id)}
}

level_text :: proc(v: json.Value, unit: string) -> string {
	if x, ok := v.(f64); ok {return fmt.aprintf("%.2f %s", x, unit)}
	if x, ok := v.(i64); ok {return fmt.aprintf("%.2f %s", f64(x), unit)}
	return "unavailable"
}
