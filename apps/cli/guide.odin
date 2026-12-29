package main

import "../../src/api"
import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"

@(private = "file")
Guide_Topic :: struct {
	name, group, summary, usage, op_prefix: string,
	flags, examples, tips:                  []string,
}

@(private = "file")
GUIDE_COMMON_FLAGS := [?]string {
	"--project DIR.sigproj   Target a project directory (default: current directory)",
	"--json                  Emit machine-readable JSON on stdout",
	"--help, -h              Show top-level or command help",
}

// Bounded command catalog (tab-separated): name, group, op_prefix, summary, usage, flags(;), examples(;), tip.
// Canonical apply op schemas are derived live from api.schemas() to avoid manual drift.
@(private = "file")
GUIDE_TABLE :: `
new	Start		Create an empty portable .sigproj directory	sig new NAME|PATH		sig new Sketch	Appends .sigproj when omitted.
studio	Start		Create an editable demo with original instruments	sig studio NAME|PATH [--style STYLE]	--style STYLE  afterglow (default) or hyperhouse	sig studio Afterglow;sig studio "Sugar Voltage" --style hyperhouse	Afterglow is eight bars at 106 BPM. Hyperhouse is a 24-bar production at 134 BPM.
config	Start		Design native workspaces and controls in Lua 5.4	sig config path | example | schema | show | check [FILE|-] | install FILE|- [--expect HASH] [--dry-run] | export	--expect HASH  Require the current revision when replacing config.lua;--dry-run  Validate without writing	sig config example > studio.lua;sig config check studio.lua;sig config install studio.lua;sig config export > portable.lua	Only the local user can load a script. A project never supplies code.
loopback	Start		Estimate recording offset from a local cable loopback WAV	sig loopback reference FILE.wav | measure TAKE.wav [--channel 1|2] [--offset N]	--channel 1|2  Connected reference output for a mono take;--offset N  Recording offset in frames when the take was placed	sig loopback reference Probe.wav;sig reference Probe.wav Test --linear;sig loopback measure Take.wav --offset -240 --json	Feedback risk. Disconnect headphones and speakers, disable direct and software input monitoring and start with low line levels. Record from zero with a one-bar count-in. Use the original Take WAV. Settings stay unchanged.
reference	Start		Start a new project from a local WAV, MP3 or FLAC	sig reference SOURCE DEST [--bpm BPM] [--linear]	--bpm BPM  Set the grid to 20..400 BPM without changing playback speed;--linear  Start with an audio clip as in New from recording	sig reference take.wav Session --bpm 128 --linear	Copies the source into a new project. Default tempo is 120 BPM.
template	Start		Save reusable project setups or full arrangements	sig template list | save NAME [--setup-only] | new NAME DEST	--setup-only  Keep routing, effects and sounds with empty slots;--expected-revision N  Require the saved project revision	sig --project Studio.sigproj template save Keys --setup-only;sig template new Keys Sketch	New projects have independent assets and history.
sketch	Start		Start a new project reusing samples and mixer	sig --project SOURCE sketch DESTINATION		sig --project Afterglow.sigproj sketch Idea	Copies assets and track mix without old patterns or clips.
fixture	Start		Generate a deterministic built-in PCM16 WAV fixture	sig fixture FILE.wav [--kind KIND]	--kind KIND  pulse (default), kick, snare, hat, clap, shaker, sub, keys or pluck	sig fixture kick.wav --kind kick	Useful for offline tests or seeding a new project.
watch	Inspect		Read the current revision or await newer saves as JSON Lines or text	sig watch [--after N] [--after-id HEX] [--limit N] [--timeout-ms MS]	--after N  Wait for a revision newer than N;--after-id HEX  Check the event ID while still at N;--limit N  Number of events (1..256, default 1);--timeout-ms MS  Total wait (0..600000, default 30000)	sig watch --json;sig watch --after 8 --timeout-ms 5000 --json	Saves may coalesce. Check skipped. Timeout emits an error and exits 4.
inspect	Inspect		Show project overview or one pattern's note page	sig inspect [--pattern ID] [--offset N] [--limit N]	--pattern ID  Page notes of one pattern;--offset N  Start offset (default 0);--limit N  Page size 1..512 (default 64);--expected-revision N  Require this project revision	sig --project Afterglow.sigproj inspect --json;sig inspect --pattern main --limit 16	Use sig query for filtering, projection and cross-pattern searches.
query	Inspect		Filter, project and page tracks, patterns, clips, blends, notes, expression, samples, routes, effects, presets, freezes, prints, tempos, meters, automation, track_delays, articulations, cc_fanout, macros, plugin_slots, track_colors, track_groups or note_details	sig query tracks|patterns|clips|blends|notes|expression|samples|routes|effects|automation|presets|freezes|prints|tempos|meters|track_delays|articulations|cc_fanout|macros|plugin_slots|track_colors|track_groups|note_details [FILTERS]	--fields LIST  Comma-separated fields (e.g. id,tick,velocity);--search TEXT  Case-insensitive ID/name substring;--pattern ID  Scope clips, notes, expression or note_details to one pattern;--track ID  Scope clips, routes, effects, presets, freezes, prints, automation, track_delays, articulations, cc_fanout, macros, plugin_slots, track_colors or track_groups to one track (@master for master effects/slots);--parameter PARAM  Filter automation by gain_db, pan or macro:ID;--sample ID  Scope notes to one sample;--min-key N  Minimum key, requires notes and --pattern;--max-key N  Maximum key;--min-velocity N  Minimum velocity, requires notes and --pattern;--max-velocity N  Maximum velocity;--start-tick N  Half-open lower tick bound (note onset, clip or blend overlap, tempo, meter, expression or automation point);--end-tick N  Half-open upper tick bound;--offset N  Pagination offset (default 0);--limit N  Page size 1..512 (default 64);--expected-revision N  Require this project revision	sig query notes --pattern main --sample snare --fields id,tick,velocity;sig query clips --track kit --fields id,track_name,tick,end_tick,audio --expected-revision 1 --json;sig query track_groups;sig query note_details --pattern main	Leaves project.json and history untouched.
history	Inspect		List retained undo and redo snapshots, nearest first	sig history [--expected-revision N]	--expected-revision N  Require this project revision	sig history --json	Distances are relative to the current head. Use sig diff undo or sig diff redo to inspect changes.
diff	Inspect		Compare the current project with a snapshot or proposed edits	sig diff undo [N] | redo [N] | --edits FILE.json	--edits FILE  Preview an edit batch without saving;--offset N  Number of changes to skip (default 0);--limit N  Page size 1..128 (default 32);--expected-revision N  Require this project revision	sig diff undo;sig diff redo 2 --limit 16 --json;sig diff --edits proposal.json --json	Omit N for the nearest snapshot. Use the same --expected-revision across pages to detect a changed project.
schema	Inspect		List edit operations, field types, query columns and effect parameters	sig schema		sig schema --json	Authoritative source for sig apply and MCP sig_apply commands.
capabilities	Inspect		Report installed version, schema, PPQ, voices and methods	sig capabilities		sig capabilities --json	Check methods and schema version before automating edits.
tempo	Edit	project.tempo	Set the initial tempo or a change	sig tempo BPM [--tick N] [--expected-revision N] [--dry-run]	--tick N  Change at this tick;--expected-revision N  Guard the edit;--dry-run  Validate without writing	sig tempo 123.456;sig tempo 100 --tick 3840 --dry-run	20 to 400 BPM with up to three decimal places. Use sig tempo list to page through the map and sig tempo remove --tick N to remove a change.
meter	Edit	project.meter	Set the time signature without moving notes or recordings	sig meter N/D [--tick N] [--expected-revision N] [--dry-run]	--tick N  Start a new bar here, shortening the previous one if needed;--expected-revision N  Guard the edit;--dry-run  Validate without writing	sig meter 7/8;sig meter 3/4 --tick 6720 --dry-run;sig meter list;sig meter remove --tick 6720	Use 1 to 16 beats over 2, 4, 8 or 16, at most 64 sixteenth notes per bar. Use sig meter list for the opening signature and all changes. Removing a change renumbers bars without shifting events.
track	Edit	track.	Edit tracks, colors, MIDI channels, negative/positive delay and CC fan-out	sig track add ID [--name TEXT] | rename ID NAME | set-channel ID N | delay ID MS | color ID '#RRGGBB'|none | cc-fanout ID CC,... | remove ID	--name TEXT  Display label for track add;--expected-revision N  Require this project revision;--dry-run  Validate without saving	sig track add lead --name "Lead Synth";sig track color lead '#4f9dff';sig track delay lead -80;sig track cc-fanout lead 1,11	Negative track delay (-500..+500 ms) automatically adds bar-1 lead compensation so notes stay locked to the grid. CC fan-out mirrors MIDI CCs across all track articulation channels.
group	Edit	group.	Organize mixer tracks into collapsible color-coded orchestral folder groups	sig group set ID --name TEXT [--color '#RRGGBB'] [--tracks T1,T2] [--collapsed] | collapse ID on|off | remove ID	--name TEXT  Folder label;--color HEX  Optional #RRGGBB accent;--tracks LIST  Comma-separated member track IDs;--collapsed  Start collapsed in mixer;--expected-revision N  Guard the edit;--dry-run  Validate without saving	sig group set strings --name "Strings" --color '#4f9dff' --tracks vln1,vln2,cello;sig group collapse strings on;sig group remove strings	Clicking a folder pill in the Desktop Mixer collapses or expands all member strips in one click.
articulation	Edit	articulation.	Define per-track orchestral articulation and expression maps	sig articulation set TRACK ID [--name TEXT] [--channel 0..16] [--keyswitch -1..127] [--delay MS] | remove TRACK ID	--name TEXT  Display label;--channel N  MIDI channel override 0..16;--keyswitch N  MIDI keyswitch note -1..127 (-1 disables);--delay MS  Per-articulation negative/positive delay (-500..+500 ms);--expected-revision N  Require this project revision;--dry-run  Validate without saving	sig articulation set vln leg --name "Legato" --channel 1 --delay -110;sig articulation set vln spic --name "Spiccato" --channel 9 --delay -45;sig articulation remove vln spic	Assign articulations to notes with sig note articulation PATTERN NOTE_ID ARTICULATION.
macro	Edit	macro.	Create modular rack macro knobs and link curves to any parameter	sig macro set ID [--name TEXT] [--track ID] [--value 0..1] [--bipolar] | link MACRO --kind K ... | unlink MACRO --kind K ... | value ID 0..1 | remove ID	--name TEXT  Macro label;--track ID  Owner track (omit for global);--value V  Macro position 0..1;--bipolar  Display centered around 0.5;--kind K  Target kind (track.gain, track.pan, track.delay, effect.param, plugin.param, midi.cc);--target ID  Target effect/slot ID or CC number;--param P  Target parameter name or ID;--min A  Output range start;--max B  Output range end;--curve C  linear, exp, log, step or invert;--expected-revision N  Guard the edit;--dry-run  Validate without saving	sig macro set sparkle --track vln --name "High Sparkle" --value 0.5;sig macro link sparkle --kind effect.param --target eq1 --param band4_gain --min 0 --max 6 --curve linear;sig macro value sparkle 0.8	Automate macros over time with parameter macro:<id>.
rack	Edit		Save and recall complete portable track racks (.sigrack)	sig rack save TRACK --output FILE.sigrack [--name NAME] | load TRACK FILE.sigrack	--output FILE  New destination .sigrack file;--name NAME  Rack display name;--expected-revision N  Guard the edit;--dry-run  Validate without saving	sig rack save vln --output Violins1.sigrack --name "Violins 1";sig rack load vln2 Violins1.sigrack	Bundles MIDI channel, track delay, CC fan-out, articulations, native FX (EQ/Convolver/Compressor/Limiter), live plug-in slots and macros in one undoable preset.
slot	Edit	plugin_slot.	Manage persistent live VST3 and CLAP instrument/effect slots	sig slot insert ID --role instrument|effect --format vst3|clap --class ID [--track ID] [--name TEXT] [--module PATH] [--preset ID] [--bus N] | param ID PARAM VALUE | bypass ID on|off | remove ID	--role R  instrument or effect;--format F  vst3 or clap;--class ID  Plug-in class/descriptor ID;--track ID  Owner track (omit for Master);--name TEXT  Slot label;--module PATH  Local plug-in bundle path;--preset ID  Linked project .sigstate preset;--bus N  Multi-output bus index 0..31;--expected-revision N  Guard the edit;--dry-run  Validate without saving	sig slot insert synth1 --track lead --role instrument --format clap --class com.example.synth --module ./Synth.clap;sig slot param synth1 0 0.75;sig slot bypass synth1 on	Slots run headless (0 GUI handles) until an editor is explicitly opened. Render all slots with sig plugin render-graph.
mixer	Edit	mixer.	View mixer channels and adjust levels, mute, solo or routing	sig mixer list | mute|solo TRACK on|off | set TRACK | bus TRACK --id ID | outputs TRACK DEST[:DB],... | output TRACK DEST | send TRACK DEST | remove-send TRACK DEST	--id ID  New bus ID;--name TEXT  Optional bus name;--gain DB  Channel or send gain;--pan PAN  Stereo pan from -1 to 1;--dry-run  Preview output replacement;--expected-revision N  Guard the edit	sig mixer mute bass on;sig mixer set kit --gain -3;sig mixer output kit @master;sig mixer bus kit --id drums;sig mixer outputs kit drums:-3,verb:-12	Channel gain spans -120 to +12 dB. Use outputs to replace all paths in one edit. The main output is @master if present or the first track listed. Each output level spans -120 to 0 dB.
preset	Edit	preset.	Keep named CLAP and VST3 sounds in projects and templates	sig preset import FILE --id ID | export ID --output FILE | list | assign ID TRACK | detach ID | rename ID NAME | remove ID	--name NAME  Import with a display name;--track ID  Associate with a track or filter the list;--replace  Replace an existing ID with --expected-revision N;--expected-revision N  Guard against stale revisions;--dry-run  Validate metadata edits without saving	sig preset import Keys.sigstate --id keys --track piano;sig preset list --track piano;sig preset export keys --output Copy.sigstate	Stores portable data without opening a plug-in. Only recall state and load modules you trust.
automation	Edit	automation.	Shape a track’s volume or pan over time	sig automation set TRACK gain_db|pan TICK:VALUE[:linear|step] ... | splice TRACK PARAMETER --start-tick N --end-tick N [POINT ...] | bypass TRACK PARAMETER on|off | remove TRACK PARAMETER	--expected-revision N  Guard the edit;--dry-run  Validate without saving	sig automation set kit gain_db 0:-24 1920:-3:step 3840:-6;sig query automation --track kit --parameter gain_db --json;sig automation splice kit gain_db --start-tick 1920 --end-tick 1921 1920:-6;sig automation bypass kit gain_db on;sig automation remove kit gain_db	Set replaces one lane in absolute arrangement ticks. Splice replaces only points within [start,end). Pass no points to erase that interval. Linear is the default. Gain runs from -120 to +12 dB and pan from -1 to 1. Each point shapes the following segment.
effect	Edit	effect.	List and edit EQ, compressor, limiter, unified convolver and custom DSP chains	sig effect list [OWNER] | insert OWNER KIND --id ID | set ID --set K=V,... | asset ID ASSET | bypass ID on|off | move ID INDEX | remove ID	--id ID  Unique effect ID;--asset IR  Convolver impulse (:studio, :hall, :plate, sample ID) or custom_dsp mode (:soft_clip, :tape, :wavefold, :bitcrush, :ring_mod, :mid_side, expr:<formula>);--set K=V,...  Numeric parameters to insert or update;--expected-revision N  Guard the edit;--dry-run  Validate without saving	sig effect insert vln eq --id air --set band4_gain=3.5,band4_freq=10000;sig effect insert vln custom_dsp --id sat --asset "expr:tanh(x*drive)";sig effect insert vln convolver --id room --asset :hall --set ir_start=0.05,fade_out_ms=60;sig effect insert @master limiter --id safe	Use a track ID or @master. Up to 16 inserts per track and 256 per project. custom_dsp compiles math formulas to an allocation-free RT bytecode VM. See sig schema --json for ranges.
library	Edit		Search a shared WAV library and copy sounds between projects	sig library list | add FILE | save ID | use REL --id ID	--search TEXT  Match all words in a relative path;--offset N  Number of matching paths to skip;--limit N  Page size 1..512 (default 64);--as REL  Destination path for add or save;--id ID  New sample ID for use;--expected-revision N  Guard save or use	sig library add kick.wav;sig library list --search kick;sig library use kick.wav --id kick;sig library save snare	Choose a directory with SIG_SAMPLE_LIBRARY. Copies never replace existing files.
pattern	Edit	pattern.	Create, rename, resize, clone or remove shared patterns	sig pattern create ID [--bars N] [--name TEXT] | rename ID NAME | resize ID --length N | clone SOURCE ID | remove ID	--bars N  Length in project bars for create (default 1);--name TEXT  Display label for create;--length N  Exact tick length for resize (960 per quarter note);--expected-revision N  Require this project revision;--dry-run  Validate without saving	sig pattern create verse --bars 2;sig pattern resize call --length 4800;sig pattern clone main main_b	Resize rejects lengths that would cut existing notes.
audio	Edit		Place a recording on a new or existing track	sig audio import FILE --expected-revision N [--start-tick N | --start-frame N] [--track ID] [--name TEXT] [--id ID]	--expected-revision N  Require this project revision;--start-tick N  Place the first frame at a project tick (default 0);--start-frame N  Signed start position at the source rate;--track ID  Layer on an existing track with its current routing;--name TEXT  Name the clip and any new track;--id ID  Fresh ID for created entities	sig audio import vocal.wav --expected-revision 3 --start-tick 3840;sig audio import take.flac --expected-revision 4 --track lead --id take	One undo restores the prior arrangement. The project stores its own WAV for WAV, MP3 and FLAC inputs.
print	Edit	print.	Bypass, enable or remove a channel effect print	sig print bypass|enable|remove TRACK [--expected-revision N]	--expected-revision N  Guard the edit;--dry-run  Validate without saving	sig query prints --track drums;sig print bypass drums;sig print enable drums;sig print remove drums	Use clap or vst3 bounce --print-effect with a trusted project preset to print or replace a channel effect. Bypass returns to the source. Remove keeps the source and preset.
lane	Edit	lane.	Bypass, enable or thaw a frozen MIDI lane	sig lane bypass|enable|thaw TRACK SOUND [--expected-revision N]	--expected-revision N  Require the current revision	sig query freezes --track lead;sig lane bypass lead score;sig lane enable lead score;sig lane thaw lead score	Use clap or vst3 bounce --freeze with a linked project preset to make the print. Bypass silences it. Thaw removes the print and keeps the MIDI.
sound	Edit	sound.	Create a sound or link a MIDI sound to a project preset	sig sound add ID --kind keys-v1|midi [--name TEXT] | preset ID PRESET | detach ID	--kind keys-v1|midi  Built-in keys or silent MIDI;--name TEXT  Display label (defaults to ID);--expected-revision N  Require this project revision;--dry-run  Validate without saving	sig sound add piano --kind keys-v1;sig sound add score --kind midi --name "Strings";sig sound preset score warm;sig sound detach score	Pass this ID to note insert or midi import with --sample. A preset link never runs a plug-in. MIDI sounds stay silent until you explicitly listen or render with a trusted instrument.
sample	Edit	sample.	Import a WAV, set loop frames or freeze a clip	sig sample import FILE.wav --id ID | loop ID START END | score CLIP --output FILE | freeze CLIP FILE.wav --id ID --expected-revision N	--id ID  New sample ID, also the frozen pattern ID;--sample ID  Score or freeze one lane;--whole-pattern  Score or freeze all notes;--output FILE  New score file;--expected-revision N  Optional for score, required for freeze	sig sample import kick.wav --id kick;sig sample loop keys 19200 30448;sig sample loop keys 0 0	Choose --sample ID or --whole-pattern for score and freeze. Loop frames use [START, END) with at least 32 frames. Use 0 0 to disable.
expression	Edit	expression.	Edit pattern controllers for MIDI export	sig expression insert|update PATTERN ID --kind KIND --tick N --value N --phase PHASE | remove PATTERN ID	--kind KIND  sustain, mod, pressure or bend;--tick N  Pattern tick including the end;--value N  0..127 or 0..16383 for bend, centered at 8192;--phase PHASE  before releases, attack between releases and attacks, after attacks;--expected-revision N  Guard the project revision;--dry-run  Validate without saving	sig expression insert lead wheel --kind mod --value 64 --tick 120 --phase before;sig query expression --pattern lead;sig expression remove lead wheel	Updates replace the complete event, preserving ID and tie order. Use MIDI import --expression to retain key releases and pedal moves.
note	Edit	note.	Insert, update, retime, shape per-note details/slide, remove or swap samples on notes	sig note insert|update PATTERN ID --sample ID --tick N | patch PATTERN ID [FIELDS] | detail PATTERN ID [--pan P] [--fine-pitch C] [--slide] | articulation PATTERN ID ART | transform PATTERN MODE --ids ID,... | phrase PATTERN MODE --start-tick N --end-tick N | duration PATTERN ID --duration N | remove PATTERN ID | replace-sample PATTERN SOURCE TARGET	--sample ID  WAV or sound ID;--ids LIST  1..4096 comma-separated IDs for transform;--amount N  transpose ±1..127 semitones, velocity ±1..126, strum ±1..240 ticks, humanize 1..48 ticks, legato and reverse 0;--start-tick N  First onset in a phrase;--end-tick N  Exclusive phrase end or explicit legato cutoff;--min-key N  Inclusive phrase key floor;--max-key N  Inclusive phrase key ceiling;--min-velocity N  Inclusive phrase velocity floor;--max-velocity N  Inclusive phrase velocity ceiling;--tick N  Pattern-local start tick;--key N  MIDI key 0..127 (insert and update default 60);--velocity N  Velocity 1..127 (insert and update default 127);--duration N  Gate ticks (0 plays full sample once);--pan P  Per-note stereo pan -1..+1;--fine-pitch C  Per-note detune -1200..+1200 cents;--slide  FL-style portamento pitch glide over note duration;--expected-revision N  Require this project revision;--dry-run  Validate without saving	sig note insert main n1 --sample kick --tick 0 --velocity 112;sig note detail main n1 --pan -0.35 --fine-pitch 12 --slide;sig note articulation main n1 leg;sig note transform main legato --ids n1,n2 --end-tick 1920	Use patch to preserve omitted fields. Slide notes glide active overlapping notes to their target pitch & pan across their duration with block-size-invariant phase. Run sig schema --json for mode limits.
clip	Edit	clip.	Arrange clips and comp recorded takes	sig clip create|duplicate|resize|insert|move|retrack|comp|assign|mute|remove ...	--track ID  Destination track;--tick N  Absolute start tick;--offset N  Duplicate relative to source start;--linked  Share the source pattern;--length N  Exact length in ticks;--pattern ID  Existing pattern for insert or assign, fresh ID for create, copy or detach;--name TEXT  Pattern label for create;--ids ID,ID,...  Comp 2–32 recordings on separate tracks, including the winner;--start-tick N --end-tick N  Comp from the first tick up to the exclusive end;--from-take ID --crossfade-ms N  Fade from the audible take to the muted winner and back, 1–100 ms per edge;--expected-revision N  Guard against stale edits;--dry-run  Validate without writing	sig clip create fill --track drums --tick 0 --length 3840;sig clip duplicate fill next --linked;sig clip resize next --length 1920;sig clip retrack next --track keys;sig clip comp take-a --ids take-a,take-b --start-tick 960 --end-tick 1920;sig clip comp take-b --ids take-a,take-b --start-tick 960 --end-tick 1920 --from-take take-a --crossfade-ms 5;sig clip assign main-2 --pattern fill;sig clip mute section-1 on	Use retrack to change only the track and keep exact timing. Duplicates copy the pattern unless linked. Comp keeps the original IDs on the middle pieces. By default it mutes all but the winner there. A two-take blend keeps both audible and needs at least twice the fade time plus 2 ms. Repeat the same range to change the fade or omit both options to cut. For recordings use clip.split, clip.align, clip.trim or clip.fade through sig apply.
arrangement	Edit	arrangement.	Repeat a full section across tracks as linked clips	sig arrangement repeat --start-tick N --end-tick N [--copies N]	--start-tick N  Section start tick (inclusive);--end-tick N  Section end tick (exclusive);--copies N  Contiguous copies 1..64 (default 1)	sig arrangement repeat --start-tick 0 --end-tick 30720 --copies 1	Rejects ranges crossing clip boundaries or overlapping existing clips.
apply	Edit		Validate and commit one atomic JSON edit transaction	sig apply FILE|--stdin [--dry-run]	--stdin  Read JSON transaction from stdin;--dry-run  Validate without saving or advancing revision	printf '{"version":1,"commands":[{"op":"note.transform","pattern":"call","ids":["n177"],"mode":"transpose","amount":2}]}' | sig apply --stdin --dry-run	Use expected_revision in the batch to guard a commit. See sig schema --json for available operations and fields.
undo	Edit		Revert one saved transaction, advancing revision	sig undo [--expected-revision N]	--expected-revision N  Require this project revision	sig --project Afterglow.sigproj undo --json	Retains up to 16 history snapshots.
redo	Edit		Reapply one undone transaction, advancing revision	sig redo [--expected-revision N]	--expected-revision N  Require this project revision	sig --project Afterglow.sigproj redo --json	Cleared when a new edit commits.
render	Export		Write a stereo PCM16 WAV file or audition edits without saving	sig render --output FILE.wav [--rate HZ] [--from POS --to POS | --start-tick N --end-tick N] [--edits FILE.json] [--listen-bus TRACK] [--solo-lanes LIST] [--mute-lanes LIST]	--output FILE  New destination .wav path (never overwrites);--rate HZ  Sample rate 8000..192000 (default 48000);--expected-revision N  Refuse a changed project;--from POS --to POS  BAR[:BEAT[:TICK]], starting at 1:1:0 and excluding the end;--start-tick N  Optional range start tick (pair with --end-tick);--end-tick N  Optional range end tick (exclusive);--edits FILE  Apply JSON batch transiently without saving;--listen-bus TRACK  Monitor only paths through this bus, retaining mutes;--solo-lanes LIST  Monitor comma-separated TRACK/SAMPLE pairs;--mute-lanes LIST  Exclude comma-separated TRACK/SAMPLE pairs	sig render --output mix.wav --from 1 --to 3;sig render --edits proposal.json --output audition.wav;sig render --listen-bus verb --output return.wav	Auditioning leaves project.json and history untouched.
export	Export		Print isolated sources or active master feeds as stereo PCM16 WAVs	sig export stems --output DIR [--tap source|pre-master] [--rate HZ] [--from POS --to POS | --start-tick N --end-tick N]	--output DIR  New destination directory for WAVs;--tap source|pre-master  Isolate tracks (default) or print active feeds before master effects;--rate HZ  Sample rate 8000..192000 (default 48000);--expected-revision N  Refuse a changed project;--from POS --to POS  BAR[:BEAT[:TICK]], starting at 1:1:0 and excluding the end;--start-tick N  Optional range start tick (pair with --end-tick);--end-tick N  Optional range end tick (exclusive)	sig export stems --output renders/stems --start-tick 0 --end-tick 15360;sig export stems --tap pre-master --output multitracks	Pre-master includes shared returns and writes manifest.json with omissions and clipping.
analyze	Export		Measure peaks or loudness in LUFS and dBTP without writing audio	sig analyze peaks|loudness [--rate HZ] [--from POS --to POS | --start-tick N --end-tick N] [--edits FILE.json] [--listen-bus TRACK] [--solo-lanes LIST] [--mute-lanes LIST]	--rate HZ  Sample rate 8000..192000 (default 48000);--expected-revision N  Refuse a changed project;--from POS --to POS  BAR[:BEAT[:TICK]], starting at 1:1:0 and excluding the end;--start-tick N  Optional range start tick (pair with --end-tick);--end-tick N  Optional range end tick (exclusive);--edits FILE  Measure a transient JSON batch without saving;--listen-bus TRACK  Monitor only paths through this bus, retaining mutes;--solo-lanes LIST  Monitor comma-separated TRACK/SAMPLE pairs;--mute-lanes LIST  Exclude comma-separated TRACK/SAMPLE pairs	sig analyze loudness --json;sig analyze loudness --from 1 --to 3 --edits proposal.json;sig analyze peaks --solo-lanes kit/kick,kit/snare	Both report sample peak, RMS and clipping. Loudness adds gated integrated LUFS, maximum momentary (400 ms) and short-term (3 s) LUFS and true peak. Unavailable readings are null in JSON.
midi	Export		Import or export Standard MIDI Files (SMF 0/1 PPQ, tempo and meter maps)	sig midi import FILE.mid (--sample ID | --instrument keys-v1|midi) [--tick N] [--muted] [--expression] [--source-track N] [--channel N] [--track ID] [--adopt-tempo] [--adopt-meter] [--dry-run] | export --output FILE.mid [--notes-only] [--one-shot-ticks N]	--sample ID  Existing WAV or sound assigned to imported notes;--instrument keys-v1|midi  Create one new sound for all imported tracks instead;--tick N  Placement tick for import (default 0);--source-track N  Source file track from 1, counting the conductor;--channel N  Source MIDI channel 1..16;--track ID  Place one part as a new clip on this existing Sig track;--expression  Keep CC1, CC64, bend and pressure with physical key gates for MIDI export. Requires one sound per channel;--muted  Mute each imported clip until you choose to play it;--adopt-tempo  Replace the tempo map on import;--adopt-meter  Replace the time signatures on import;--dry-run  Validate import without saving;--output FILE.mid  Destination path for export;--notes-only  Skip audio clips and export all placed notes, including muted parts;--one-shot-ticks N  Export gate for duration-0 notes (1..3840);--expected-revision N  Require this project revision	sig midi export --output renders/song.mid;sig midi import riff.mid --sample keys --dry-run;sig midi import part.mid --instrument keys-v1;sig midi import band.mid --channel 10 --track drums --sample kit --muted	New tracks inherit the source MIDI channel. Existing tracks keep their assignment. Use sig track set-channel ID N to change it. Export includes all tracks regardless of mute or solo.
transport	Serve		Read or control playback in the running desktop session	sig transport status|play|pause|stop|clear|seek TICK|loop START END|click [on [DB]|off|level DB]	--expected-revision N  Require this live revision	sig transport status;sig transport click on -18;sig transport loop 0 3840;sig transport play	The desktop must have the same project open. Click level is an integer from -60 to 0 dB. Playback controls leave history untouched.
mcp	Serve		Serve the Model Context Protocol over JSON-RPC stdio	sig mcp --project DIR [--allow-new] [--import-dir DIR] [--midi-dir DIR] [--library-dir DIR] [--transport]	--allow-new  Allow sig_new to create the designated project once;--import-dir DIR  Authorize WAV imports from one local directory;--midi-dir DIR  Authorize .mid imports from one local directory;--library-dir DIR  Allow WAV search and import from this library;--transport  Allow live desktop playback control	sig mcp --project Afterglow.sigproj --import-dir ./samples	Use sig mcp without --json for JSON-RPC lines.
keys	Preferences		Search and customize desktop keyboard shortcuts	sig keys list [SEARCH] | set ID CHORD | clear ID | reset [ID]		sig keys list transport --json;sig keys set keys.keep_take F6	Mod means Cmd on Mac and Ctrl elsewhere. Clear removes a binding. Reset restores defaults.
settings	Preferences		Show or change personal editor, audio and device settings	sig settings show | set KEY VALUE [KEY VALUE ...] | reset KEY...		sig settings show --json;sig settings set new_velocity 105 clip_snap beat	Reset takes one or more setting names.
theme	Preferences		View or customize the editor color scheme	sig theme list | show [NAME] | use NAME | set FIELD '#rrggbb' | load FILE|- | reset		sig theme list;sig theme show --json	Quote hex colors in the shell.
workspace	Preferences		Manage desktop layout presets and saved workspaces	sig workspace list | show [NAME] | use NAME | save NAME FILE|- | remove NAME | reset		sig workspace list;sig workspace show --json	Use - to read a layout from stdin.
plugin	Plug-ins		Find AU, CLAP and VST3 plug-ins or render persistent live plug-in graphs	sig plugin list [DIRECTORY] | render-graph --output OUT.wav [--rate HZ]	--output FILE  Destination WAV for render-graph;--rate HZ  Sample rate 8000..192000 (default 48000)	sig plugin list --json;sig --project Song.sigproj plugin render-graph --output mix.wav --json	Inspect and run only plug-ins you trust. Headless graph rendering allocates 0 native GUI handles.
au	Plug-ins		Inspect or bounce a trusted Audio Unit on macOS	sig au list | inspect MFR SUB | bounce MFR SUB SRC.wav --output DST.wav	--set K=V,...  Parameter overrides;--output FILE  New destination file	sig au list	Use the manufacturer and subtype from the list.
clap	Plug-ins		Inspect or bounce a trusted CLAP plug-in	sig clap inspect PLUGIN | save-state PLUGIN --output FILE.sigstate | bounce PLUGIN [SOURCE.wav | --track ID --project DIR.sigproj --expected-revision N [--lane MIDI_SOUND_ID] [--in-mix]] (--output OUT.wav | --freeze) | bounce PLUGIN --project DIR.sigproj --track ID --preset ID --expected-revision N (--print-effect | --pre-insert --output OUT.wav)	--plugin-id ID  Select one plug-in;--state FILE  Restore a trusted Sig instance snapshot;--preset ID  Recall a trusted project preset with --project DIR.sigproj;--track ID  Print a track or bus after inserts and fader automation;--lane MIDI_SOUND_ID  Print a MIDI lane through an instrument before the track mixer;--freeze  Adopt a pre-fader print with --track, --lane and its linked --preset;--print-effect  Attach a reversible channel effect before native inserts on a source track with --track and --preset at 48 kHz;--pre-insert  Write the same effect to --output without editing the project;--in-mix  Print the full mix including the effect or instrument;--expected-revision N  Pin the project revision, required with --track;--set ID=VALUE,...  Parameter overrides;--notes KEY:VELOCITY:START_MS:DURATION_MS,...  Instrument events;--score FILE  Tick score from sample score;--rate HZ  Instrument or track sample rate;--output FILE  New destination file	sig clap inspect ./Example.clap;sig clap bounce ./Example.clap source.wav --output result.wav;sig --project Song.sigproj clap inspect ./Example.clap --preset keys;sig clap bounce ./Effect.clap --project Song.sigproj --track drums --expected-revision 3 --in-mix --output mix.wav;sig clap bounce ./Keys.clap --project Song.sigproj --track lead --lane score --preset warm --expected-revision 12 --freeze;sig clap bounce ./Effect.clap --project Song.sigproj --track drums --preset drive --expected-revision 3 --print-effect	Choose a trusted module explicitly. Use either --state or --preset. Use a WAV or saved project track for effects or --lane, --notes or --score for instruments. Channel effect prints reject overrides, incoming routes and clipped output.
vst3	Plug-ins		Inspect or bounce a trusted VST3 plug-in	sig vst3 inspect PLUGIN | save-state PLUGIN --output FILE.sigstate | bounce PLUGIN [SOURCE.wav | --track ID --project DIR.sigproj --expected-revision N [--lane MIDI_SOUND_ID] [--in-mix]] (--output OUT.wav | --freeze) | bounce PLUGIN --project DIR.sigproj --track ID --preset ID --expected-revision N (--print-effect | --pre-insert --output OUT.wav)	--plugin-id ID  Select one plug-in;--state FILE  Restore a trusted Sig instance snapshot;--preset ID  Recall a trusted project preset with --project DIR.sigproj;--track ID  Print a track or bus after inserts and fader automation;--lane MIDI_SOUND_ID  Print a MIDI lane through an instrument before the track mixer;--freeze  Adopt a pre-fader print with --track, --lane and its linked --preset;--print-effect  Attach a reversible channel effect before native inserts on a source track with --track and --preset at 48 kHz;--pre-insert  Write the same effect to --output without editing the project;--in-mix  Print the full mix including the effect or instrument;--expected-revision N  Pin the project revision, required with --track;--set ID=VALUE,...  Parameter overrides;--notes KEY:VELOCITY:START_MS:DURATION_MS,...  Instrument events;--score FILE  Tick score from sample score;--rate HZ  Instrument or track sample rate;--output FILE  New destination file	sig vst3 inspect ./Example.vst3;sig vst3 bounce ./Example.vst3 source.wav --output result.wav;sig --project Song.sigproj vst3 inspect ./Example.vst3 --preset keys;sig vst3 bounce ./Effect.vst3 --project Song.sigproj --track drums --expected-revision 3 --in-mix --output mix.wav;sig vst3 bounce ./Keys.vst3 --project Song.sigproj --track lead --lane score --preset warm --expected-revision 12 --freeze;sig vst3 bounce ./Effect.vst3 --project Song.sigproj --track drums --preset drive --expected-revision 3 --print-effect	Choose a trusted module explicitly. Use either --state or --preset. Use a WAV or saved project track for effects or --lane, --notes or --score for instruments. Channel effect prints reject overrides, incoming routes and clipped output.
`

// Intercept top-level and contextual help before flag parsing.
// Returns (exit_code, true) when handled, or (0, false) to continue normal dispatch.
guide :: proc(args: []string, machine: bool) -> (int, bool) {
	if len(args) == 0 {guide_show_overview(guide_topics(), machine); return 0, true}
	help_flag := false
	pos: [dynamic]string
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		if a == "--" {break}
		if a == "--help" || a == "-h" {help_flag = true; continue}
		if a == "--json" {continue}
		if strings.has_prefix(a, "--") {
			if guide_takes_value(a[2:]) &&
			   i + 1 < len(args) &&
			   !strings.has_prefix(args[i + 1], "--") {
				i += 1
			}
			continue
		}
		append(&pos, a)
	}
	is_help := len(pos) > 0 && pos[0] == "help"
	if !help_flag && !is_help {return 0, false}
	topics := guide_topics()
	query_topics := pos[1:] if is_help else pos[:]
	if len(query_topics) == 0 {
		guide_show_overview(topics, machine)
		return 0, true
	}
	topic, ok := guide_find(topics, query_topics[0])
	if !ok {
		msg := fmt.aprintf("unknown help topic %q; run sig --help", query_topics[0])
		if machine {
			data, _ := api.failure("usage", msg)
			fmt.println(string(data))
		} else {
			fmt.eprintf("sig: %s\n", msg)
		}
		return 2, true
	}
	guide_show_topic(topic, machine)
	return 0, true
}

@(private = "file")
guide_topics :: proc() -> []Guide_Topic {
	lines := strings.split(strings.trim_space(GUIDE_TABLE), "\n")
	out := make([dynamic]Guide_Topic, 0, len(lines))
	for line in lines {
		cols := strings.split(line, "\t")
		assert(len(cols) == 8)
		append(
			&out,
			Guide_Topic {
				name = cols[0],
				group = cols[1],
				op_prefix = cols[2],
				summary = cols[3],
				usage = cols[4],
				flags = guide_split_semi(cols[5]),
				examples = guide_split_semi(cols[6]),
				tips = cols[7:8],
			},
		)
	}
	return out[:]
}

@(private = "file")
guide_split_semi :: proc(s: string) -> []string {
	if s == "" {return {}}
	return strings.split(s, ";")
}

@(private = "file")
guide_takes_value :: proc(key: string) -> bool {
	return strings.contains(
		",project,after,after-id,timeout-ms,bpm,expect,import-dir,midi-dir,library-dir,expected-revision,gain,pan,set,as,asset,notes,score,plugin-id,state,preset,one-shot-ticks,kind,phase,value,style,fields,search,name,id,output,edits,tap,listen-bus,solo-lanes,mute-lanes,track,pattern,sample,instrument,source-track,channel,ids,from-take,crossfade-ms,amount,min-key,max-key,min-velocity,max-velocity,offset,limit,rate,tick,length,from,to,start-tick,start-frame,end-tick,copies,bars,key,duration,velocity,delay,keyswitch,min,max,curve,role,format,class,module,bus,target,param,color,tracks,fine-pitch,",
		fmt.tprintf(",%s,", key),
	)
}

@(private = "file")
guide_find :: proc(topics: []Guide_Topic, name: string) -> (Guide_Topic, bool) {
	key := "export" if name == "stems" else name
	known_op := false
	if dot := strings.index_byte(key, '.'); dot > 0 {
		if key in api.schemas() {
			known_op = true
			key = key[dot + 1:] if key[:dot] == "project" else key[:dot]
		}
	}
	if name == "parameter.set" {key = "effect"}
	if strings.has_prefix(name, "plugin_slot.") {key = "slot"}
	for t in topics {
		if t.name == key {return t, true}
	}
	if known_op {
		for t in topics {
			if t.name == "apply" {return t, true}
		}
	}
	return {}, false
}

@(private = "file")
guide_ops :: proc(prefix: string) -> api.Schemas {
	out := make(api.Schemas)
	if prefix == "" {return out}
	for op, fields in api.schemas() {
		if op == prefix ||
		   (strings.has_suffix(prefix, ".") && strings.has_prefix(op, prefix)) ||
		   (prefix == "project.tempo" && strings.has_prefix(op, "tempo.")) ||
		   (prefix == "project.meter" && strings.has_prefix(op, "meter.")) ||
		   (prefix == "effect." && op == "parameter.set") {out[op] = fields}
	}
	return out
}

@(private = "file")
guide_show_overview :: proc(topics: []Guide_Topic, machine: bool) {
	if machine {
		Item :: struct {
			name, group, summary, usage: string,
		}
		cmds := make([]Item, len(topics))
		for t, i in topics {cmds[i] = {t.name, t.group, t.summary, t.usage}}
		data, _ := json.marshal(struct {
			ok:           bool,
			version:      string,
			help:         string,
			common_flags: []string,
			commands:     []Item,
			schema_hint:  string,
		} {
			true,
			api.VERSION,
			HELP,
			GUIDE_COMMON_FLAGS[:],
			cmds,
			"sig schema --json",
		}, {sort_maps_by_key = true})
		fmt.println(string(data))
		return
	}
	fmt.printf("Sig %s — programmable audio workstation\n\n", api.VERSION)
	fmt.println("Usage: sig [--project DIR.sigproj] COMMAND [--json]")
	fmt.println("Workflow: sig studio Demo && sig --project Demo.sigproj query notes --limit 8")
	group := ""
	for t in topics {
		if t.group != group {group = t.group; fmt.printf("\n%s:\n", group)}
		fmt.printf("  %-13s %s\n", t.name, t.summary)
	}
	fmt.println("\nHelp: sig help COMMAND | sig COMMAND --help | sig schema --json")
	fmt.println("Exit: 0 ok, 1 project/audio, 2 invalid input, 3 busy/conflict, 4 watch timeout.")
}

@(private = "file")
guide_show_topic :: proc(t: Guide_Topic, machine: bool) {
	ops := guide_ops(t.op_prefix)
	if machine {
		Reply :: struct {
			ok:                                      bool,
			version, command, group, summary, usage: string,
			common_flags, flags, examples, tips:     []string,
			operations:                              api.Schemas,
			schema_hint:                             string,
		}
		data, _ := json.marshal(
			Reply {
				true,
				api.VERSION,
				t.name,
				t.group,
				t.summary,
				t.usage,
				GUIDE_COMMON_FLAGS[:],
				t.flags,
				t.examples,
				t.tips,
				ops,
				"sig schema --json",
			},
			{sort_maps_by_key = true},
		)
		fmt.println(string(data))
		return
	}
	fmt.printf("%s — %s\n\nUsage:\n  %s\n", t.name, t.summary, t.usage)
	if len(t.flags) > 0 {
		fmt.println("\nFlags:")
		for f in t.flags {fmt.printf("  %s\n", f)}
	}
	if len(ops) > 0 {
		fmt.println("\nCanonical apply ops (derived from sig schema):")
		names := make([]string, len(ops))
		idx := 0
		for op in ops {names[idx] = op; idx += 1}
		slice.sort(names)
		for op in names {
			fields := ops[op]
			fnames := make([]string, len(fields))
			fi := 0
			for k in fields {fnames[fi] = k; fi += 1}
			slice.sort(fnames)
			fmt.printf("  %-20s ", op)
			fmt.print("{")
			for k, i in fnames {
				if i > 0 {fmt.print(", ")}
				fmt.printf("%s: %s", k, fields[k])
			}
			fmt.println("}")
		}
	}
	if len(t.examples) > 0 {
		fmt.println("\nExamples:")
		for ex in t.examples {fmt.printf("  %s\n", ex)}
	}
	if len(t.tips) > 0 {
		fmt.println("\nTips:")
		for tip in t.tips {fmt.printf("  %s\n", tip)}
	}
}
