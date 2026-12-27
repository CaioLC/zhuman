#!/bin/sh
# Composition boundary check — see `src/ui_client/README.md`, "Where geometry is read". It
# covers the authoring tiers (`src/pages/` and the foundation compositions in `src/ui_client/`),
# not the mechanism files beneath them.
#
# Eight tiers. The first two split hard failures from an inventory, because an allowlist per
# call would be brittle:
#
#   1. Hard failures. Protocol knowledge that has one home now and no legitimate use in a
#      page or template: the control lifecycle ritual (register focus, publish control state),
#      loop ids formatted from an index (a format string made only of `{d}`/`{s}` and id
#      characters, under an allocator's or `std.mem`'s `print`, or the deprecated `allocPrint`/`bufPrint`), and structural key arithmetic. Any hit
#      fails the check.
#
#   2. Inventory. Geometry read-back, pass-through probes, device-pixel sizing, semantic and
#      cursor publication, focus requests, pointer capture. These are allowed only inside a
#      component that owns geometry or a host service, or a page placing an overlay root; the
#      README paragraph names them. The check prints every site so an audit can compare
#      the list against that record, and fails when a site appears in a file not on the
#      approved list below. Both tiers match spellings, not types: a new way to read
#      geometry is added to the pattern here, or it goes uncounted.
#
#   3. The engines' imports. `src/ui/` and `src/ecs/` are packages of their own (each with its
#      `build.zig.zon`); an import in either of anything but `std`, `builtin` or that package's
#      own files fails.
#
#   4. Pages lay out; only templates paint. A page (a file under `src/pages/` outside
#      `templates/`) places nodes — `div`, `spacer`, `with_size`/`with_flow`/`with_gap`/
#      `with_layout`, or `box`/`leaf`/`set` with an empty style spec `.{}` — and composes the
#      shelf; a styled, text or `label` node belongs to a template
#      (`src/pages/templates/copy.zig` holds the prose leaves), because a style chosen in a
#      page is art direction that drifts. The debug page is exempt:
#      the audit harness paints by design, and so are the helpers beside the pages, which build
#      no nodes. Any hit fails the check.
#
#   5. The UI build holds `*const World`. A page or template reads components and writes events
#      (`ctx.res.events.writer(T)`); a component write is a system's. A `pub fn` under
#      `src/pages/` whose signature (from `pub fn` to the brace that opens its body) names a
#      mutable world, `*World` not preceded by `const `, fails; the fixture harness is a page like
#      any other and seeds the run through events (`DebugPoke`). A private test helper may hold
#      a mutable world; it is not reached from a build. Any hit fails the check.
#
#   6. The UI changes the simulation only by dispatching events. A page or template reads
#      components, resources, queries (`ha.sim.queries`) and the views, and asks for a change by
#      writing an event (`ctx.res.events.writer(T)`); a system is the schedule's to run,
#      and returns nothing for a page to read. A line of code under `src/pages/` that names
#      `ha.sim.systems` (`sim.systems`, or an import of a file under `systems/`) fails, except
#      in a test file (`*_test.zig`) and in a file's tests, the code after its `// ==== Tests`
#      marker line (a file whose tests reach a system opens them with one). Any hit fails the
#      check.
#
#   7. Systems coordinate through the schedule's order and through events, nowhere else. A file
#      under `src/sim/systems/` imports no other file under `src/sim/systems/`, nor
#      `schedule.zig`, which names them all, its tests included; every `pub fn` in one is a
#      system `src/sim/schedule.zig` registers, so what a system shares with no one stays
#      private to its file; and a file under `src/sim/queries/` imports no system. Any hit
#      fails the check.
#
#   8. The simulation does not reach the UI. No file under `src/sim/` imports a file under
#      `ui_client/` or the engine `ui`: what the UI works with that is its own is the UI
#      context's, not a resource. `sdl3` is imported only by `res.zig`, which names the
#      device's handles, and by `kernel/font.zig`, `kernel/assets.zig` and `kernel/input.zig`,
#      which wrap it. And no system takes the whole `Resources`: its signature lists its groups
#      in `Res` and `ResMut`. Any hit fails the check.
#
# Run from anywhere: `sh tools/boundary_check.sh`. Exit 0 when clean, 1 on a failure.

cd "$(dirname "$0")/.." || exit 2

status=0
scope="src/pages src/ui_client/modal.zig src/ui_client/tooltip.zig src/ui_client/text_input.zig"

hard='registerFocus\(|registerRovingFocus\(|publishControlState\(|(allocPrint|bufPrint|mem\.print|arena\.print|\ba\.print)\([^"]*"([a-z_]|\{[sd]\})*\{d\}([a-z_]|\{[sd]\})*"|ha\.ui\.key(_i)?\(|retainState\('
hits=$(grep -rnE "$hard" $scope --include='*.zig' | grep -vE '^[^:]+:[0-9]+:\s*//')
if [ -n "$hits" ]; then
    echo "boundary: lifecycle wiring, formatted ids or key arithmetic in a page or template:"
    echo "$hits"
    status=1
fi

paint='\.with_style\(|\.text(_fit)?\(|\.label(_fit)?\('
# The helpers beside the pages (`eating`, `query`) build no nodes: they are
# math a page or template reads, and `query`'s `row.text(...)` is a field read, not a text leaf.
pages=$(find src/pages -name '*.zig' -not -path 'src/pages/templates/*' -not -name debug_page.zig \
    -not -name eating.zig -not -name query.zig)
hits=$(grep -nE "$paint" $pages | grep -vE '^[^:]+:[0-9]+:\s*//')
# A `Props` constructor or `set` paints when its style spec (the last argument) is not `.{}`.
# A call wrapped over lines is flagged at its first line, so keep a page's calls on one.
styled=$(grep -nE '\.(box|boxi|leaf|leafi|set)\(.*\.\{' $pages | grep -vE '^[^:]+:[0-9]+:\s*//' | grep -vE ', \.\{\}\);\s*(//.*)?$')
hits=$(printf '%s\n%s' "$hits" "$styled" | grep -v '^$')
if [ -n "$hits" ]; then
    echo "boundary: a page paints (a styled or text node belongs to a template):"
    echo "$hits"
    status=1
fi

inventory='\.pass_through\(\)|\.pass_through = true|\.probe\(\)|setPassThrough\(|prior_geometry\(|\.rect\((parent\.)?ctx\)|rectOf\(|priorGeometry(Of)?\(|with_size_px\(|with_offset_px\(|view\.dp\(|capturePointer\(|releasePointerCapture\(|semantics\.publish\(|cursor\.request\(|requestFocus\(|consumeFlag\('
# Components that own geometry or a host service, the game's dialog shell, and the debug page
# (its tooltip fixture is placed and clamped like a production tooltip). A template test file
# (`*_test.zig`) reads stamped geometry to aim its synthetic pointer.
approved='^src/(ui_client/(modal|tooltip|text_input)\.zig|pages/templates/(scroll_view|slider|terminal|tabs|capital_row|eating_policy|modal|catalog_controls|stock_token|[a-z_]+_test)\.zig|pages/debug_page\.zig):'
sites=$(grep -rnE "$inventory" $scope --include='*.zig' | grep -vE '^[^:]+:[0-9]+:\s*//')
echo "boundary: geometry and host-service sites (review against the roadmap's approved list):"
echo "$sites" | sed 's/^/  /'
strays=$(echo "$sites" | grep -vE "$approved")
if [ -n "$strays" ]; then
    echo "boundary: sites in files that are not approved components:"
    echo "$strays"
    status=1
fi

root=$(pwd -P)
for pkg in src/ui src/ecs; do
    engine=$(grep -rnE '@import\("[^"]+"\)' "$pkg" --include='*.zig' | grep -vE '^[^:]+:[0-9]+:\s*//' |
        while IFS=: read -r file line text; do
            printf '%s\n' "$text" | grep -oE '@import\("[^"]+"\)' | while read -r match; do
                target=${match#@import(\"}
                target=${target%\")}
                case "$target" in
                    std | builtin) continue ;;
                    *.zig | *.zon)
                        case "$(realpath -m "$(dirname "$file")/$target")" in
                            "$root"/"$pkg"/*) continue ;;
                        esac
                        ;;
                esac
                echo "$file:$line: $match"
            done
        done)
    if [ -n "$engine" ]; then
        echo "boundary: the engine imports something outside $pkg:"
        echo "$engine"
        status=1
    fi
done

# The UI build holds `*const World` (tier 5).
pages_all=$(find src/pages -name '*.zig')
mutable=$(awk '
    /^[[:space:]]*pub fn / { sig = 1 }
    sig {
        line = $0
        sub(/\/\/.*/, "", line)
        gsub(/const \*World/, "", line)
        if (line ~ /\*World([^A-Za-z0-9_]|$)/) print FILENAME ":" FNR ": " $0
        if ($0 ~ /\{[[:space:]]*(\/\/.*)?$/) sig = 0
    }
' $pages_all)
if [ -n "$mutable" ]; then
    echo "boundary: a page or template takes a mutable world (the UI build holds *const World):"
    echo "$mutable"
    status=1
fi

# The UI changes the simulation only by dispatching events (tier 6).
pages_ui=$(find src/pages -name '*.zig' -not -name '*_test.zig')
systems=$(awk '
    FNR == 1 { tests = 0 }
    /^\/\/ =+ Tests/ { tests = 1 }
    !tests {
        line = $0
        sub(/\/\/.*/, "", line)
        if (line ~ /sim\.systems([^A-Za-z0-9_]|$)/ || line ~ /@import\("[^"]*systems\//) print FILENAME ":" FNR ": " $0
    }
' $pages_ui)
if [ -n "$systems" ]; then
    echo "boundary: a page or template names a system (the UI changes the simulation only by dispatching events):"
    echo "$systems"
    status=1
fi

# Systems coordinate through the schedule and events (tier 7).
crossed=$(grep -nE '@import\("(\./[^"]+|\.\./systems/[^"]+|\.\./schedule\.zig)"\)' src/sim/systems/*.zig | grep -vE '^[^:]+:[0-9]+:\s*//')
if [ -n "$crossed" ]; then
    echo "boundary: a system imports another system or the schedule (systems coordinate through the schedule's order and events):"
    echo "$crossed"
    status=1
fi
unscheduled=$(grep -noE '^pub fn [A-Za-z_0-9]+' src/sim/systems/*.zig | while IFS=: read -r file line decl; do
    name=${decl#pub fn }
    grep -qE "\.$name([^A-Za-z0-9_]|\$)" src/sim/schedule.zig || echo "$file:$line: pub fn $name"
done)
if [ -n "$unscheduled" ]; then
    echo "boundary: a public function in a systems file that the schedule does not register (a helper is private to its file):"
    echo "$unscheduled"
    status=1
fi
reads=$(grep -rnE '@import\("[^"]*systems/[^"]+"\)' src/sim/queries --include='*.zig' | grep -vE '^[^:]+:[0-9]+:\s*//')
if [ -n "$reads" ]; then
    echo "boundary: a query imports a system (a query reads, and imports nothing under systems/):"
    echo "$reads"
    status=1
fi

# The simulation does not reach the UI (tier 8).
reaches=$(grep -rnE '@import\("([^"]*ui_client/[^"]*|ui|sdl3)"\)' src/sim --include='*.zig' | grep -vE '^[^:]+:[0-9]+:\s*//' | grep -vE '^src/sim/(res|kernel/(font|assets|input))\.zig:[0-9]+:.*"sdl3"')
if [ -n "$reaches" ]; then
    echo "boundary: a simulation file imports the UI, or SDL outside res.zig and the kernel files that wrap it:"
    echo "$reaches"
    status=1
fi
whole=$(for file in src/sim/systems/*.zig; do
    awk -v file="$file" '
        /^pub fn / { sig = ""; start = NR; open = 1 }
        open { sig = sig $0; if ($0 ~ /\{[ \t\r]*$/) { if (sig ~ /[^A-Za-z0-9_]Resources[^A-Za-z0-9_]/) print file ":" start ": " sig; open = 0 } }
    ' "$file"
done)
if [ -n "$whole" ]; then
    echo "boundary: a system takes the whole Resources (a system lists its groups in Res and ResMut):"
    echo "$whole"
    status=1
fi

exit $status
