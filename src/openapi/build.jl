"""
pm dict section names `build_openapi_system` fully consumes.

This tracks whether a section is *read*, not whether every row becomes a component:
`"load"`/`"distributed_generation"` are listed even though an unmatched
distributed-generation entry is an error, and `"area_interchange"` is folded into each
`Area`'s `ext` rather than emitted as its own component.
"""
const _CONSUMED_PM_SECTIONS = (
    "bus", "load", "distributed_generation", "gen", "storage",
    "branch", "3w_transformer", "dcline", "vscline", "interarea_transfer",
    "shunt", "switched_shunt", "facts",
    "switch", "breaker", "generic_connector", "impedance_correction",
    "area_interchange", "substation", "contingency", "monitor",
)

"""
pm dict sections `build_openapi_system` deliberately does not read, each with the reason
it is safe to ignore rather than a tracked gap. The only sanctioned form of silent skip.
"""
const KNOWN_UNCONSUMED_PM_SECTIONS = Dict(
    "areas" =>
        "MATPOWER's native `mpc.areas` table; PSCB's own `read_area!` for it is commented out " *
        "(\"not all matpower files define areas even when bus definitions contain area " *
        "references\") — the oracle itself never consumes this section.",
    "owner" =>
        "PSS/E OWNER records (generator/branch ownership shares); PSCB's oracle never reads " *
        "this section and no PSY/schema field represents ownership.",
    "zone" =>
        "PSS/E ZONE name records; PSCB's oracle only cross-checks it for an empty-zone " *
        "warning (`read_loadzones!`) — LoadZone identity and peaks come from each bus's own " *
        "`zone` number, never from this section's `zone_name`.",
    "multisection_line" =>
        "PSS/E MULTI-SECTION LINE groupings (segment lists for contingency resolution); every " *
        "segment is already emitted as its own branch or switching device and the schemas " *
        "have no grouping type.",
    "solver_settings" =>
        "PSS/E SYSTEM-WIDE DATA solver settings; write_solver_settings writes them to " *
        "their own JSON file and the OpenAPI document has no field for them.",
)

"""
Error, naming every non-empty pm dict section [`build_openapi_system`](@ref) neither
reads nor has allow-listed, so a document missing whole categories of components is never
mistaken for a complete one. Scalar keys (`baseMVA`, `source_type`, ...) are excluded by
the `AbstractDict` test rather than by an explicit list.
"""
function _check_unconsumed_sections(data::Dict)
    unconsumed = Tuple{String, Int}[]
    for (key, value) in data
        if key in _CONSUMED_PM_SECTIONS || haskey(KNOWN_UNCONSUMED_PM_SECTIONS, key) ||
           !(value isa AbstractDict) || isempty(value)
            continue
        end
        push!(unconsumed, (String(key), length(value)))
    end
    if isempty(unconsumed)
        return
    end
    sort!(unconsumed; by = first)
    named = join(("$key ($count)" for (key, count) in unconsumed), ", ")
    throw(
        IS.DataFormatError(
            "build_openapi_system cannot read $(length(unconsumed)) non-empty pm dict " *
            "section(s), and none is on KNOWN_UNCONSUMED_PM_SECTIONS: $named",
        ),
    )
end

"""
Assemble an `OpenAPISystem` from `pm_data`.

Reader order is a dependency order: load zones before buses, buses before every reader
that resolves a bus by id, and [`read_attributes!`](@ref) last since it looks up
already-registered transformer ids by name. Before returning, errors on every non-empty
pm dict section no reader touched and `KNOWN_UNCONSUMED_PM_SECTIONS` does not excuse, so
a caller never mistakes a partial document for a complete one.

`power_units` selects the convention the values are stored in, same as
[`OpenAPISystem`](@ref): `"NATURAL_UNITS"` (the default) leaves every reader's MW/MVAr/MVA
values as computed; `"COMPONENT_BASE"` additionally runs [`apply_device_base_conversion!`](@ref)
over the built document, converting every power-family field into per-unit on the
component's own device base (or the system base, for the few types with none of their own) —
the document PowerSystems' `ComponentBaseUnit` importer expects. Keyword arguments — the
`*_name_formatter`s the PSS/E metadata reimport path needs — are threaded through to every
reader unconsumed.

The document holds the inputs of the case.
It states the system frequency of a RAW header. A MATPOWER case has none.
A machine regulates a bus voltage when it is in service, sits at a bus of type 2 or 3, and has
a machine control mode (`WMOD`) other than 2 or 3.
It then writes no reactive power setpoint.
Its voltage setpoint lands on the bus it regulates.
Its reactive power limits are recorded as written and play no part in this rule; the power
flow decides whether to enforce them.
A PV or REF bus that no device regulates takes the bus voltage (`VM`) of the file as its
`voltage_setpoint`, for example when its machines are out of service, have `WMOD` 2 or 3, or
regulate another bus. The parser logs one message with these buses.
An in-service machine at a bus of type 3 has no active power setpoint.
A machine at an area-slack bus and the renewables made from `DGEN` load records keep theirs.
Bus types are the file's codes, except that an area-slack bus is typed SLACK.
Node-breaker files carry the type on the node bus.

When regulating devices (machines, FACTS devices in normal mode and VSC converters under AC
voltage control) ask one bus for different voltages, compared with no tolerance, the bus keeps
the voltage of the first device that has a reactive power range, or of the first device when
none has one, and each disagreement logs a warning:
`Bus 7 is regulated to two different voltages: <device> asks for 1.02 pu, <device> asks for
1.03 pu; keeping 1.02 pu`.
Devices come in the order machines, FACTS devices, VSC converters, each by index.
A machine has a reactive power range when its maximum exceeds its minimum; FACTS devices and
VSC converters always have one.
A regulating device whose regulated bus is not a bus of the case throws an
`IS.DataFormatError`:
`<device> regulates bus 99, which is not a bus of the case`.
"""
function build_openapi_system(
    pm_data::PowerModelsData;
    power_units::AbstractString = "NATURAL_UNITS",
    kwargs...,
)
    return first(_build_power_flow_case(pm_data; power_units = power_units, kwargs...))
end

"""
An empty document with the system frequency of the case, in Hz. A RAW header states it
(`BASFRQ`), and the reader takes 60 Hz for an empty field. A MATPOWER case has none, so its
document does not state one. The same is true for a value that is not positive and finite, with
a warning.
"""
function _empty_document(data::Dict)
    if !haskey(data, "base_frequency")
        return PC.SystemDocument()
    end
    frequency = Float64(data["base_frequency"])
    if !_is_valid_frequency(frequency)
        @warn "The case header gives a system frequency of $frequency Hz. The document does not state a frequency, so its reader uses a default."
        return PC.SystemDocument()
    end
    return PC.SystemDocument(; frequency = frequency)
end

"""
Build the input document of `pm_data` and, in the same pass, record the solved operating
point the case file carries: every bus voltage, the active and reactive power of every
in-service machine, and the branch flows when the file has them.
See [`build_openapi_system`](@ref) for the keyword arguments.
"""
function _build_power_flow_case(
    pm_data::PowerModelsData;
    power_units::AbstractString = "NATURAL_UNITS",
    kwargs...,
)
    data = pm_data.data
    if isempty(data["bus"])
        throw(IS.DataFormatError("pm_data has no buses"))
    end
    sys = OpenAPISystem(
        Float64(data["baseMVA"]),
        _empty_document(data);
        power_units = power_units,
    )
    rec = RecordedOutputs(data["source_type"])

    read_loadzones!(sys, data; kwargs...)
    read_bus!(sys, rec, data; kwargs...)
    read_loads!(sys, data; kwargs...)
    read_generation!(sys, rec, data; kwargs...)
    read_branches!(sys, rec, data; kwargs...)
    read_3w_transformers!(sys, data; kwargs...)
    read_switch_breaker!(sys, data; kwargs...)
    read_dc_branches!(sys, data; kwargs...)
    read_shunts!(sys, data; kwargs...)
    read_attributes!(sys, data; kwargs...)
    read_contingencies!(sys, data; kwargs...)
    apply_device_base_conversion!(sys)

    _check_unconsumed_sections(data)
    return sys, rec
end

"""
    build_openapi_system(raw_file; kwargs...)
    build_openapi_system(raw_file, dyr_file; kwargs...)

Read a PSS/E `.raw` file, and optionally its `.dyr` dynamic data file, into an
`OpenAPISystem`. The `kwargs` are those of the `PowerModelsData` method of `build_openapi_system`.

With a `.dyr` file, each generator that has a record gets a dynamic injection and its
function blocks, and names the injection in `dynamic_injector`. The system frequency in Hz
comes from the `.raw` case header (`BASFRQ`). A generator without a record, or a classical
machine with zero inertia, becomes a `Source`. A generator type that cannot carry dynamic
data and has a record is an error.
"""
function build_openapi_system(raw_file::AbstractString; kwargs...)
    return build_openapi_system(PowerModelsData(raw_file); kwargs...)
end

function build_openapi_system(
    raw_file::AbstractString,
    dyr_file::AbstractString;
    kwargs...,
)
    return build_openapi_system(
        PowerModelsData(raw_file);
        dyr = parse_dyr(dyr_file),
        kwargs...,
    )
end

"""
    build_openapi_system(pm_data, dyr; kwargs...)

As `build_openapi_system(raw_file, dyr_file)`, with `dyr` from `parse_dyr`.
"""
function build_openapi_system(
    pm_data::PowerModelsData,
    dyr::DynamicRecords;
    kwargs...,
)
    return build_openapi_system(pm_data; dyr = dyr, kwargs...)
end

"""
    write_power_flow_case(dir, pm_data; kwargs...)
    write_power_flow_case(dir, raw_file; kwargs...)
    write_power_flow_case(dir, raw_file, dyr_file; kwargs...)
    write_power_flow_case(dir, pm_data, dyr; kwargs...)

Parse a case once, write its three products in `dir`, and return the input document as an
`OpenAPISystem`, as [`build_openapi_system`](@ref) does with the same arguments. The products
are:

  - Inputs: the input document, as the system bundle of the outputs artifact.
  - Outputs: the solved operating point the case carries, as an outputs artifact.
  - Settings: the solver settings, as `settings.json` in the format of
    [`write_solver_settings`](@ref). A case without solver settings (PSS/E v33 and older,
    MATPOWER, or no SYSTEM-WIDE DATA block) has no settings file, and an `@info` says so.

The artifact holds one `power_flow` model with one time step.
It holds the voltage magnitude and angle of every bus as the file states them.
It holds the active and reactive power (`PG` and `QG`) of every in-service machine at a bus
of any type.
An out-of-service machine has no row.
For a Matpower file whose branch rows have the solved columns 14–17, it also holds the
active and reactive flows at both ends of each AC branch.
Its system bundle is the returned document.
The artifact does not change the returned system.

The system holds the inputs, and the rules for regulating machines, setpoints and bus types
are those of [`build_openapi_system`](@ref).
That function documents the two `IS.DataFormatError` cases a user can meet from the file's
content: conflicting regulated voltages and an unresolvable regulated bus.

`dir` is created when it does not exist.
Each of these throws an `ArgumentError` before anything is written: `pm_data` that is not in
per unit (parsed with `pm_data_corrections = false`), and an artifact or a `settings.json`
already in `dir`.
The same error follows when a recorded entry lists a component more than once, lists one
that is not in the document, or leaves out a component of a type whose entry covers every
component.
The generator entries cover the in-service generators of a type, and the check that the
active and reactive power entries list the same generators throws when they differ.

PowerFlows reads the artifact into the `PowerFlowData` of a system built from the returned
document, on the case's MVA base, with `load_outputs!`. The artifact holds the start state
of the solve; `load_outputs!` takes no keyword for it.
"""
function write_power_flow_case(dir::AbstractString, pm_data::PowerModelsData; kwargs...)
    if get(pm_data.data, "per_unit", false) != true
        throw(
            ArgumentError(
                "pm_data is not in per unit, so its voltages and flows cannot be written " *
                "as per-unit and radian outputs; parse the case with " *
                "`pm_data_corrections = true`",
            ),
        )
    end
    (sys, rec) = _build_power_flow_case(pm_data; kwargs...)
    # A `settings.json` from another case would pass as the settings of this one.
    settings_path = joinpath(dir, SOLVER_SETTINGS_FILE)
    if ispath(settings_path)
        throw(ArgumentError("$settings_path already exists"))
    end
    _write_artifact(dir, sys, rec)
    if has_solver_settings(pm_data)
        write_solver_settings(settings_path, pm_data)
    else
        @info "The case has no solver settings, so $dir has no $SOLVER_SETTINGS_FILE"
    end
    return sys
end

function write_power_flow_case(dir::AbstractString, raw_file::AbstractString; kwargs...)
    return write_power_flow_case(dir, PowerModelsData(raw_file); kwargs...)
end

function write_power_flow_case(
    dir::AbstractString,
    raw_file::AbstractString,
    dyr_file::AbstractString;
    kwargs...,
)
    return write_power_flow_case(
        dir,
        PowerModelsData(raw_file);
        dyr = parse_dyr(dyr_file),
        kwargs...,
    )
end

function write_power_flow_case(
    dir::AbstractString,
    pm_data::PowerModelsData,
    dyr::DynamicRecords;
    kwargs...,
)
    return write_power_flow_case(dir, pm_data; dyr = dyr, kwargs...)
end
