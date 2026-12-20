"""
Allocates component ids and resolves the cross-references found in a PowerModels dict.

The schemas link components by integer id, but the pm dict links them other ways: by
bus number (`branch["f_bus"]`), by component name, and by area or zone number. This
translates those.

Ids come from a single counter shared by every type, matching GridDB's `entities` table
where an id identifies a component without also needing its type. This is why a bus
number cannot double as an id.

Id allocation is delegated to `document` rather than kept in a second counter that could
drift from the document's own. Not serialized: every lookup index here is recoverable
from the emitted document. `dynamic_injectors` maps a static generator name to the id of its
dynamic injection, set before the generator is staged so the generator can name it.
`windings_without_controlled_bus` lists, as `(transformer, winding)`, each transformer
winding whose voltage control names no controlled bus, in reading order.
"""
struct IdRegistry
    document::PC.SystemDocument
    by_name::Dict{Tuple{String, String}, Int}
    by_bus_number::Dict{Int, Int}
    arcs::Dict{Tuple{Int, Int}, Int}
    by_source::Dict{Tuple{String, Any}, Int}
    last_registered::Base.RefValue{Int}
    dynamic_injectors::Dict{String, Int}
    windings_without_controlled_bus::Vector{Tuple{String, Int}}
end

function IdRegistry(document::PC.SystemDocument)
    return IdRegistry(
        document,
        Dict{Tuple{String, String}, Int}(),
        Dict{Int, Int}(),
        Dict{Tuple{Int, Int}, Int}(),
        Dict{Tuple{String, Any}, Int}(),
        Ref(0),
        Dict{String, Int}(),
        Tuple{String, Int}[],
    )
end

"""Allocate an id without associating it with a name. For types the schemas give
no `name` field, such as `Arc`."""
function next_id!(reg::IdRegistry)
    return PC.next_id!(reg.document)
end

"""Allocate an id for `name` within `type_name`. Throws if that pair is taken."""
function register!(reg::IdRegistry, type_name::AbstractString, name::AbstractString)
    key = (String(type_name), String(name))
    if haskey(reg.by_name, key)
        throw(
            IS.DataFormatError(
                "duplicate component: type=$type_name name=$name already has id=$(reg.by_name[key])",
            ),
        )
    end
    id = next_id!(reg)
    reg.by_name[key] = id
    reg.last_registered[] = id
    return id
end

"""Map the pm dict entry `(section, key)` to the id of the most recent registered component.
Call it right after the maker that builds the component of that entry."""
function record_source!(reg::IdRegistry, section::AbstractString, key)
    reg.by_source[(String(section), key)] = reg.last_registered[]
    return
end

function get_source_id(reg::IdRegistry, section::AbstractString, key)
    source = (String(section), key)
    if !haskey(reg.by_source, source)
        throw(
            IS.DataFormatError("no component built from pm dict section=$section key=$key"),
        )
    end
    return reg.by_source[source]
end

"""Register a bus under both its name and its pm dict bus number."""
function register_bus!(reg::IdRegistry, number::Int, name::AbstractString)
    if haskey(reg.by_bus_number, number)
        throw(
            IS.DataFormatError(
                "duplicate bus number=$number already has id=$(reg.by_bus_number[number])",
            ),
        )
    end
    id = register!(reg, "ACBus", name)
    reg.by_bus_number[number] = id
    return id
end

function has_id(reg::IdRegistry, type_name::AbstractString, name::AbstractString)
    return haskey(reg.by_name, (String(type_name), String(name)))
end

function get_id(reg::IdRegistry, type_name::AbstractString, name::AbstractString)
    key = (String(type_name), String(name))
    if !haskey(reg.by_name, key)
        throw(IS.DataFormatError("unknown component: type=$type_name name=$name"))
    end
    return reg.by_name[key]
end

has_bus_id(reg::IdRegistry, number::Int) = haskey(reg.by_bus_number, number)

function get_bus_id(reg::IdRegistry, number::Int)
    if !haskey(reg.by_bus_number, number)
        throw(IS.DataFormatError("unknown bus number=$number"))
    end
    return reg.by_bus_number[number]
end

"""
Return the id of the arc between two buses and whether it was created here.

Keyed on the ordered pair so parallel circuits share one `Arc`: PSS/E allows several
`CKT`s on the same bus pair.
"""
function arc_id!(reg::IdRegistry, from_id::Int, to_id::Int)
    key = (from_id, to_id)
    if haskey(reg.arcs, key)
        return reg.arcs[key], false
    end
    id = next_id!(reg)
    reg.arcs[key] = id
    return id, true
end

"""
Resolve a bare name to `(type_name, id)`, searching only `type_names`.

A name alone is not unique across every component type: an area and a load zone can
share the same pm dict number, and PSS/E allows a bus and a load to share a name.
"""
function find_by_name(reg::IdRegistry, type_names, name::AbstractString)
    matches = Tuple{String, Int}[]
    for type_name in type_names
        key = (String(type_name), String(name))
        if haskey(reg.by_name, key)
            push!(matches, (String(type_name), reg.by_name[key]))
        end
    end
    if isempty(matches)
        throw(
            IS.DataFormatError(
                "no component named $name among types [$(join(type_names, ", "))]",
            ),
        )
    end
    if length(matches) > 1
        found = join([m[1] for m in matches], ", ")
        throw(IS.DataFormatError("ambiguous name=$name matches types [$found]"))
    end
    return matches[1]
end

"""Record winding `suffix` of transformer `record` as voltage control with no controlled bus."""
function record_winding_without_controlled_bus!(
    reg::IdRegistry,
    record::AbstractString,
    suffix::Int,
)
    push!(reg.windings_without_controlled_bus, (String(record), suffix))
    return
end

get_windings_without_controlled_bus(reg::IdRegistry) = reg.windings_without_controlled_bus

"""
Bus id for a regulated-bus reference stated as a bus number, or `nothing` for the device's
own bus. Zero (PSS/E's "local") and the device's own bus both mean the own bus: the schemas
reject a `remote_regulated_bus` equal to the connection bus. A bus number that is not a bus of
the case warns and gives `nothing`.
"""
function _remote_regulated_bus(reg::IdRegistry, bus_number::Int, own_bus_id::Int)
    if iszero(bus_number)
        return nothing
    end
    if !has_bus_id(reg, bus_number)
        @warn "Regulated bus $bus_number is not a bus of the case. The device is taken to regulate its own bus."
        return nothing
    end
    regulated_id = get_bus_id(reg, bus_number)
    if regulated_id == own_bus_id
        return nothing
    end
    return regulated_id
end
