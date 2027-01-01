# PSS/E `.dyr` dynamic data reader.
#
# Two steps. `parse_dyr_text` reads text into bus => (model, id) => parameter vector.
# `assemble_dyr` groups the models of one (bus, id) into a `DyrRecord`: the injection kind
# and an ordered list of function blocks. Each block has a SiennaSchemas class name, a schema
# type name and a dictionary keyed by schema field names. Phase 2 turns the records into
# OpenAPI objects. It must also supply what a `.dyr` file does not hold (see `DyrRecord`).

#################################################################################
# Field sources

"Source of one schema field in a PSS/E parameter vector. Indices count from 1."
abstract type DyrSource end

struct DyrReal <: DyrSource
    index::Int
end

struct DyrInt <: DyrSource
    index::Int
end

struct DyrBool <: DyrSource
    index::Int
end

"Flag that is true if the flags at both indices are true."
struct DyrBoth <: DyrSource
    first::Int
    second::Int
end

"Parameter that holds an integer code. The schema field is a string."
struct DyrString <: DyrSource
    index::Int
end

struct DyrConst{T} <: DyrSource
    value::T
end

"Value with the opposite sign."
struct DyrNegative <: DyrSource
    index::Int
end

"Rate limits `(min, max)`. The closing rate becomes the lower limit with any sign in the record."
struct DyrRateLimits <: DyrSource
    closing::Int
    opening::Int
end

"Pair `(min, max)` read from two indices."
struct DyrMinMax <: DyrSource
    min::Int
    max::Int
end

"Pair `(up, down)` read from two indices."
struct DyrUpDown <: DyrSource
    up::Int
    down::Int
end

"Pair `(dbd1, dbd2)` read from two indices."
struct DyrDbd <: DyrSource
    dbd1::Int
    dbd2::Int
end

"Pair `(fdbd1, fdbd2)` read from two indices."
struct DyrFdbd <: DyrSource
    fdbd1::Int
    fdbd2::Int
end

"Vector of two or three values read from the given indices."
struct DyrArray <: DyrSource
    indices::Vector{Int}
end

DyrArray(indices::Int...) = DyrArray(collect(indices))

"Two points `[(t0, v0), (t1, v1)]`. Each point is a (time index, value index) pair."
struct DyrPoints <: DyrSource
    t0::Int
    v0::Int
    t1::Int
    v1::Int
end

"Points `(x, y)` from pairs of consecutive values. Pairs of zeros at the end are unused points."
struct DyrTable <: DyrSource
    indices::UnitRange{Int}
end

"Quadratic saturation coefficients `(A, B)` from the pair `Se(1.0), Se(1.2)`."
struct DyrQuadraticSaturation <: DyrSource
    se1::Int
    se2::Int
end

"Exponential saturation coefficients `(A, B)` from the pair `Se(1.0), Se(1.2)`."
struct DyrExponentialSaturation <: DyrSource
    se1::Int
    se2::Int
end

"Reference to another block of the same record, given by its class name. Phase 2 replaces it with the block id."
struct DyrRef <: DyrSource
    class::String
end

Base.:(==)(a::DyrRef, b::DyrRef) = a.class == b.class

"One function block of a model: schema class, schema type and field sources."
struct DyrBlock
    class::String
    type::String
    fields::Vector{Pair{String, DyrSource}}
end

"A PSS/E model. The `kind` is `:generator`, `:inverter` or `:der`."
struct DyrModel
    kind::Symbol
    blocks::Vector{DyrBlock}
end

#################################################################################
# Value conversion

function _dyr_param(values::Vector{Float64}, index::Int, context::AbstractString)
    if index > length(values)
        throw(
            DataFormatError(
                "$context has $(length(values)) parameters, but the mapping needs parameter $index",
            ),
        )
    end
    return values[index]
end

function _dyr_integer(x::Float64, context::AbstractString)
    if !isinteger(x)
        throw(DataFormatError("$context: expected an integer, got $x"))
    end
    return Int(x)
end

function dyr_value(s::DyrReal, values::Vector{Float64}, context::AbstractString)
    return _dyr_param(values, s.index, context)
end

function dyr_value(s::DyrInt, values::Vector{Float64}, context::AbstractString)
    return _dyr_integer(_dyr_param(values, s.index, context), context)
end

function dyr_value(s::DyrString, values::Vector{Float64}, context::AbstractString)
    return string(_dyr_integer(_dyr_param(values, s.index, context), context))
end

function dyr_value(s::DyrBool, values::Vector{Float64}, context::AbstractString)
    x = _dyr_param(values, s.index, context)
    if iszero(x)
        return false
    elseif isone(x)
        return true
    end
    throw(DataFormatError("$context: expected a flag 0 or 1, got $x"))
end

# Both flags are read first, so that a wrong value in either one is an error.
function dyr_value(s::DyrBoth, values::Vector{Float64}, context::AbstractString)
    return dyr_value(DyrBool(s.first), values, context) &
           dyr_value(DyrBool(s.second), values, context)
end

dyr_value(s::DyrConst, ::Vector{Float64}, ::AbstractString) = s.value

dyr_value(s::DyrRef, ::Vector{Float64}, ::AbstractString) = s

dyr_value(s::DyrNegative, values::Vector{Float64}, context::AbstractString) =
    -_dyr_param(values, s.index, context)

function dyr_value(s::DyrRateLimits, values::Vector{Float64}, context::AbstractString)
    return (
        min = -abs(_dyr_param(values, s.closing, context)),
        max = _dyr_param(values, s.opening, context),
    )
end

function dyr_value(s::DyrMinMax, values::Vector{Float64}, context::AbstractString)
    return (
        min = _dyr_param(values, s.min, context),
        max = _dyr_param(values, s.max, context),
    )
end

function dyr_value(s::DyrUpDown, values::Vector{Float64}, context::AbstractString)
    return (
        up = _dyr_param(values, s.up, context),
        down = _dyr_param(values, s.down, context),
    )
end

function dyr_value(s::DyrDbd, values::Vector{Float64}, context::AbstractString)
    return (
        dbd1 = _dyr_param(values, s.dbd1, context),
        dbd2 = _dyr_param(values, s.dbd2, context),
    )
end

function dyr_value(s::DyrFdbd, values::Vector{Float64}, context::AbstractString)
    return (
        fdbd1 = _dyr_param(values, s.fdbd1, context),
        fdbd2 = _dyr_param(values, s.fdbd2, context),
    )
end

function dyr_value(s::DyrArray, values::Vector{Float64}, context::AbstractString)
    return [_dyr_param(values, i, context) for i in s.indices]
end

function dyr_value(s::DyrPoints, values::Vector{Float64}, context::AbstractString)
    return [
        [_dyr_param(values, s.t0, context), _dyr_param(values, s.v0, context)],
        [_dyr_param(values, s.t1, context), _dyr_param(values, s.v1, context)],
    ]
end

function dyr_value(s::DyrTable, values::Vector{Float64}, context::AbstractString)
    points = [
        (x = _dyr_param(values, i, context), y = _dyr_param(values, i + 1, context))
        for i in s.indices[1:2:end]
    ]
    last_used = findlast(point -> !(iszero(point.x) && iszero(point.y)), points)
    return points[1:something(last_used, 0)]
end

"""
Coefficients `(A, B)` of `Se(x) = B (x - A)^2 / x` fitted to `Se(E1)` and `Se(E2)`.
A zero value gives `(0.0, 0.0)`, no saturation, as in the PSS/E results for `Se(E1) = 0`.
"""
function _dyr_saturation_coefficients(
    E::NTuple{2, Float64},
    Se::NTuple{2, Float64},
    context::AbstractString,
)
    if iszero(E[1]) || iszero(E[2]) || iszero(Se[1]) || iszero(Se[2])
        return [0.0, 0.0]
    end
    if (E[2] <= E[1]) || (Se[2] <= Se[1])
        throw(DataFormatError("$context: saturation data is inconsistent, Se = $Se"))
    end
    A =
        (1.0 / (Se[2] * E[2] - Se[1] * E[1])) * (
            E[1] * E[2] * (Se[2] - Se[1]) -
            sqrt(E[1] * E[2] * Se[1] * Se[2] * (E[1] - E[2])^2)
        )
    B = Se[2] * E[2] / (E[2] - A)^2
    if abs(B - Se[1] * E[1] / (E[1] - A)^2) > 1e-2
        throw(DataFormatError("$context: saturation fit failed, Se = $Se"))
    end
    return [A, B]
end

function dyr_value(
    s::DyrQuadraticSaturation,
    values::Vector{Float64},
    context::AbstractString,
)
    Se = (_dyr_param(values, s.se1, context), _dyr_param(values, s.se2, context))
    return _dyr_saturation_coefficients((1.0, 1.2), Se, context)
end

"Coefficients `(A, B)` of `Se = B x^A`. Same formula as psy5."
function dyr_value(
    s::DyrExponentialSaturation,
    values::Vector{Float64},
    context::AbstractString,
)
    Se = (_dyr_param(values, s.se1, context), _dyr_param(values, s.se2, context))
    if iszero(Se[1]) || iszero(Se[2])
        @warn "$context: Se = $Se has a zero value. Ignoring saturation."
        return [0.0, 0.0]
    end
    if Se[2] <= Se[1]
        throw(DataFormatError("$context: saturation data is inconsistent, Se = $Se"))
    end
    return [log(Se[2] / Se[1]) / log(1.2), Se[1]]
end

#################################################################################
# Reader

const DyrParameters = Dict{Int, Dict{Tuple{String, String}, Vector{Float64}}}

function _dyr_strip_comments(text::AbstractString)
    kept = String[]
    for line in split(text, '\n')
        if !startswith(strip(line), "//")
            push!(kept, line)
        end
    end
    return join(kept, "\n")
end

# A record of a user-written model is `bus 'USRMDL' id 'NAME'` and six integers before the
# values. The third and the fourth integer count the values.
const DYR_USER_MODEL = "USRMDL"

function _dyr_user_values(values::Vector{Float64}, context::AbstractString)
    n = sum(i -> _dyr_integer(_dyr_param(values, i, context), context), (3, 4))
    if length(values) != 6 + n
        throw(
            DataFormatError(
                "$context: the record announces $n values, and it has $(length(values) - 6)",
            ),
        )
    end
    return values[7:end]
end

function _dyr_parse_record!(
    parsed::DyrParameters,
    record::AbstractString,
    location::AbstractString,
)
    tokens = split(replace(replace(record, "'" => ""), "," => " "))
    if length(tokens) < 3
        throw(DataFormatError("$location: record needs bus, model and id, got `$record`"))
    end
    bus = tryparse(Int, tokens[1])
    if isnothing(bus)
        throw(DataFormatError("$location: bus `$(tokens[1])` is not an integer"))
    end
    model = String(tokens[2])
    id = String(tokens[3])
    is_user_model = model == DYR_USER_MODEL
    if is_user_model
        if length(tokens) < 4
            throw(DataFormatError("$location: user model without a name, got `$record`"))
        end
        model = String(tokens[4])
    end
    values = Float64[]
    for token in tokens[(is_user_model ? 5 : 4):end]
        x = tryparse(Float64, token)
        if isnothing(x)
            throw(
                DataFormatError(
                    "$location: bus $bus, model $model, id $id: `$token` is not a number",
                ),
            )
        end
        push!(values, x)
    end
    if is_user_model
        values = _dyr_user_values(values, "$location: bus $bus, model $model, id $id")
    end
    models = get!(parsed, bus, Dict{Tuple{String, String}, Vector{Float64}}())
    if haskey(models, (model, id))
        throw(DataFormatError("$location: duplicate record for bus $bus, $model, id $id"))
    end
    models[(model, id)] = values
    return
end

"""
Parse `.dyr` text into a dictionary indexed by bus number. Each bus holds a dictionary
indexed by `(model, id)` with the parameter vector of the record.

A `/` ends a record. A record can span many lines. A line that starts with `//` is a comment.
"""
function parse_dyr_text(text::AbstractString; source::AbstractString = "dyr text")
    text = _dyr_strip_comments(text)
    parsed = DyrParameters()
    position = 1
    while true
        stop = findnext('/', text, position)
        if isnothing(stop)
            rest = strip(text[position:end])
            if !isempty(rest)
                throw(DataFormatError("$source: record without terminator `/`: `$rest`"))
            end
            break
        end
        record = strip(text[position:prevind(text, stop)])
        if !isempty(record)
            _dyr_parse_record!(parsed, record, source)
        end
        position = nextind(text, stop)
    end
    return parsed
end

"Parse a `.dyr` file. See [`parse_dyr_text`](@ref)."
function parse_dyr_file(file::AbstractString)
    if lowercase(splitext(file)[2]) != ".dyr"
        throw(DataFormatError("$file is not a .dyr file type"))
    end
    return parse_dyr_text(read(file, String); source = file)
end

#################################################################################
# Assembly

"A schema function block: its schema type name and field dictionary."
struct DyrComponent
    type::String
    fields::Dict{String, Any}
end

"""
Dynamic data of one (bus, id). The field `kind` is `:generator`, `:inverter` or `:der`.
The field `components` lists class => component in schema order. A generator record has
`base_machine` (when the machine type needs it), `synchronous_machine_dynamics`, `shaft`,
`excitation_system_dynamics`, `turbine_governor_dynamics` and `power_system_stabilizer_dynamics`,
and `dynamic_injection` when a record has fields of the generator itself.
An inverter record has `converter`, `active_power_control`, `reactive_power_control`,
`inner_control`, `dc_source`, `reference_frame_rotation` and `filter`. It has no
`current_limitation`: the schema allows null. A `:der` record has `dynamic_injection`.

A `.dyr` file does not hold these values. Phase 2 must set them from the static data:
`name`, `base_power` and `frequency_ref` of the injection, `R` (RSORCE) and `Xd_p` (XSORCE) of
`BaseMachine`, `R` of the other machines, and `rf` (RSORCE) and `lf` (XSORCE) of the
`RLFilter` of a grid-forming inverter.
"""
struct DyrRecord
    bus::Int
    id::String
    kind::Symbol
    components::Vector{Pair{String, DyrComponent}}
end

function get_component(record::DyrRecord, class::AbstractString)
    for (c, component) in record.components
        if c == class
            return component
        end
    end
    throw(KeyError(class))
end

has_component(record::DyrRecord, class::AbstractString) =
    any(c == class for (c, _) in record.components)

const DYR_CLASS_ORDER = Dict{Symbol, Vector{String}}(
    :generator => [
        "base_machine",
        "synchronous_machine_dynamics",
        "shaft",
        "excitation_system_dynamics",
        "turbine_governor_dynamics",
        "power_system_stabilizer_dynamics",
        "dynamic_injection",
    ],
    :inverter => [
        "converter",
        "active_power_control",
        "reactive_power_control",
        "inner_control",
        "dc_source",
        "reference_frame_rotation",
        "filter",
    ],
    :der => ["dynamic_injection"],
)

# psy5 `_assign_missing_components!`: AVRFixed(1.0), TGFixed(1.0), PSSFixed(0.0).
const DYR_GENERATOR_DEFAULTS = Dict{String, DyrComponent}(
    "excitation_system_dynamics" =>
        DyrComponent("AVRFixed", Dict{String, Any}("Vf" => 1.0)),
    "turbine_governor_dynamics" =>
        DyrComponent("TGFixed", Dict{String, Any}("efficiency" => 1.0)),
    "power_system_stabilizer_dynamics" =>
        DyrComponent("PSSFixed", Dict{String, Any}("V_pss" => 0.0)),
)

# psy5: AverageConverter(750, 2.75), RLFilter(0, 0), FixedFrequency(), FixedDCSource(750).
const DYR_INVERTER_DEFAULTS = Dict{String, DyrComponent}(
    "converter" => DyrComponent(
        "AverageConverter",
        Dict{String, Any}("rated_voltage" => 750.0, "rated_current" => 2.75),
    ),
    "filter" => DyrComponent("RLFilter", Dict{String, Any}("rf" => 0.0, "lf" => 0.0)),
    # Its frequency is the one of the case, which is in the RAW file.
    "reference_frame_rotation" => DyrComponent("FixedFrequency", Dict{String, Any}()),
    "dc_source" => DyrComponent("FixedDCSource", Dict{String, Any}("voltage" => 750.0)),
)

# A generator can have no base machine and no record for its own fields.
const DYR_OPTIONAL_CLASSES = ("base_machine", "dynamic_injection")

dyr_defaults(::Val{:generator}) = DYR_GENERATOR_DEFAULTS
dyr_defaults(::Val{:inverter}) = DYR_INVERTER_DEFAULTS
dyr_defaults(::Val{:der}) = Dict{String, DyrComponent}()

"""
Warn when an IEEEG1 record names a second unit, on the low-pressure shaft. The schema has no
field for its bus `JBUS` and id `M`, so the document holds only the fractions `K2` to `K8`.
"""
function _warn_second_unit(values::Vector{Float64}, context::AbstractString)
    bus = _dyr_integer(_dyr_param(values, 1, context), context)
    if !iszero(bus)
        id = _dyr_integer(_dyr_param(values, 2, context), context)
        @warn "$context: the governor also drives unit $id at bus $bus. The schema has no field for a second unit, so the document does not have this link."
    end
    return
end

"""
Warn about the dead bands of the hydro governors that the schema has no field for: the one of
the gate, the hysteresis, and a lower side that is not the opposite of the upper one.
"""
function _warn_dead_bands(model::String, values::Vector{Float64}, context::AbstractString)
    param(i) = _dyr_param(values, i, context)
    dropped = if model == "HYG3"
        !iszero(param(16)) || !iszero(param(36)) || param(37) != -param(35)
    elseif model == "HYGOVR1"
        !iszero(param(2)) || !iszero(param(21))
    else
        false
    end
    if dropped
        @warn "$context: the document has only the upper side of the dead band of the speed. The schema has no field for the other dead bands and the hysteresis."
    end
    return
end

"""
Warn when a REEC_C battery starts at a limit of its state of charge. REEC_C then stops the
charge or the discharge, and the schema has no field for the state of charge.
"""
function _warn_state_of_charge(values::Vector{Float64}, context::AbstractString)
    initial, highest, lowest = (_dyr_param(values, i, context) for i in 48:50)
    if !(lowest < initial < highest)
        @warn "$context: the battery starts at a limit of its state of charge. The schema has no field for it, so the document does not stop the charge or the discharge."
    end
    return
end

# Union of the field names that the table gives to each (class, type).
function _dyr_block_fields()
    fields = Dict{Tuple{String, String}, Set{String}}()
    for model in values(DYR_MODEL_TABLE)
        for block in model.blocks
            union!(
                get!(fields, (block.class, block.type), Set{String}()),
                first.(block.fields),
            )
        end
    end
    return fields
end

# Records whose outer controls are the ones of REEC_D.
const DYR_REEC_D_RECORDS = ("REECDU1", "REECC1")

# Blocks of a model. The plant control of REEC_D has the same fields as the one of REEC_B, but
# the types of its outer controls are other ones.
function _dyr_blocks(
    model::String,
    id::String,
    bus_data::Dict{Tuple{String, String}, Vector{Float64}},
)
    blocks = DYR_MODEL_TABLE[model].blocks
    if model == "REPCA1" && any(m -> haskey(bus_data, (m, id)), DYR_REEC_D_RECORDS)
        return [
            DyrBlock(b.class, replace(b.type, r"AB$" => "AD"), b.fields) for b in blocks
        ]
    end
    return blocks
end

# Only the outer controls of REEC_B and REEC_D can have a plant control before them.
_takes_plant_control(type::String) = endswith(type, r"RenewableControllerA[BD]")

"""
Set `Plant_Flag` in the two outer controls. Without a REPCA1 record there is no plant control,
and its fields stay out of the document.
"""
function _set_plant_flag!(components::Dict{String, DyrComponent}, has_plant::Bool)
    for class in keys(DYR_PLANT_FIELDS)
        if haskey(components, class) && _takes_plant_control(components[class].type)
            components[class].fields["Plant_Flag"] = has_plant
        end
    end
    return
end

function _dyr_required_fields(class::String, type::String, has_plant::Bool)
    fields = DYR_BLOCK_FIELDS[(class, type)]
    if !haskey(DYR_PLANT_FIELDS, class)
        return fields
    end
    return (has_plant ? union : setdiff)(fields, DYR_PLANT_FIELDS[class])
end

function _dyr_merge!(
    components::Dict{String, DyrComponent},
    block::DyrBlock,
    values::Vector{Float64},
    context::AbstractString,
)
    fields = Dict{String, Any}(
        name => dyr_value(source, values, context) for (name, source) in block.fields
    )
    if !haskey(components, block.class)
        components[block.class] = DyrComponent(block.type, fields)
        return
    end
    existing = components[block.class]
    if existing.type != block.type
        throw(
            DataFormatError(
                "$context: class $(block.class) has both $(existing.type) and $(block.type)",
            ),
        )
    end
    for (name, value) in fields
        if haskey(existing.fields, name) && existing.fields[name] != value
            throw(
                DataFormatError(
                    "$context: field $name of $(block.type) has conflicting values",
                ),
            )
        end
        existing.fields[name] = value
    end
    return
end

function _dyr_finish(
    bus::Int,
    id::String,
    kind::Symbol,
    components::Dict{String, DyrComponent},
    models::Vector{String},
)
    where_ = "bus $bus, id $id ($(join(models, ", ")))"
    has_plant = "REPCA1" in models
    for (class, component) in components
        missing_fields =
            setdiff(
                _dyr_required_fields(class, component.type, has_plant),
                keys(component.fields),
            )
        if !isempty(missing_fields)
            throw(
                DataFormatError(
                    "$where_: $class $(component.type) lacks fields $(sort!(collect(missing_fields))). A companion model is missing from the .dyr file",
                ),
            )
        end
    end
    _set_plant_flag!(components, has_plant)
    for (class, default) in dyr_defaults(Val(kind))
        if !haskey(components, class)
            components[class] = default
        end
    end
    ordered = Pair{String, DyrComponent}[]
    for class in DYR_CLASS_ORDER[kind]
        if haskey(components, class)
            push!(ordered, class => components[class])
        elseif kind != :generator || !(class in DYR_OPTIONAL_CLASSES)
            throw(
                DataFormatError(
                    "$where_: no model for $class. A companion model is missing from the .dyr file",
                ),
            )
        end
    end
    return DyrRecord(bus, id, kind, ordered)
end

function _dyr_assemble_bus(bus::Int, bus_data::Dict{Tuple{String, String}, Vector{Float64}})
    kinds = Dict{String, Symbol}()
    components = Dict{String, Dict{String, DyrComponent}}()
    models = Dict{String, Vector{String}}()
    for (model, id) in sort!(collect(keys(bus_data)))
        context = "bus $bus, model $model, id $id"
        if !haskey(DYR_MODEL_TABLE, model)
            @warn "$model at bus $bus, id $id, not supported. Skipping data."
            continue
        end
        if model == "IEEEG1"
            _warn_second_unit(bus_data[(model, id)], context)
        end
        if model == "REECC1"
            _warn_state_of_charge(bus_data[(model, id)], context)
        end
        _warn_dead_bands(model, bus_data[(model, id)], context)
        entry = DYR_MODEL_TABLE[model]
        if get!(kinds, id, entry.kind) != entry.kind
            throw(
                DataFormatError(
                    "$context: id is used by a $(kinds[id]) model and a $(entry.kind) model",
                ),
            )
        end
        id_components = get!(components, id, Dict{String, DyrComponent}())
        push!(get!(models, id, String[]), model)
        for block in _dyr_blocks(model, id, bus_data)
            _dyr_merge!(id_components, block, bus_data[(model, id)], context)
        end
    end
    records = Dict{String, DyrRecord}()
    for id in sort!(collect(keys(components)))
        records[id] = _dyr_finish(bus, id, kinds[id], components[id], models[id])
    end
    return records
end

"""
Group the models of each (bus, id) into a [`DyrRecord`](@ref). The input comes from
[`parse_dyr_text`](@ref). The result is indexed by bus, then by id.

A model that is not in the mapping table gives a warning and is skipped. A (bus, id) with
missing companion models gives an error: a generator needs a machine and a shaft model, an
inverter needs REECB1, REECC1, REECDU1, REGFMA1 or REGFMB1U. Without REPCA1, `Plant_Flag`
is false. A missing exciter, governor or stabilizer, converter, filter, DC source or
frequency estimator takes the default of [`dyr_defaults`](@ref).
"""
function assemble_dyr(data::DyrParameters)
    assembled = Dict{Int, Dict{String, DyrRecord}}()
    for bus in sort!(collect(keys(data)))
        assembled[bus] = _dyr_assemble_bus(bus, data[bus])
    end
    return assembled
end

"Read a `.dyr` file into records indexed by bus and id."
parse_dyr(file::AbstractString) = assemble_dyr(parse_dyr_file(file))
