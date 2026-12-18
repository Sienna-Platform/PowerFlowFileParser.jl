# `PowerModelsData(file)` defaults `pm_data_corrections = true`, which runs PowerModels'
# `_make_per_unit!`: every power quantity in `data` (including load pd/qd) arrives as
# system per-unit on `baseMVA`, not natural units. The schemas' ActivePower/
# ReactivePower quantities have no "pu" row, so every power value this file writes is
# multiplied back by `baseMVA` before `set_value!` — the conversion the document
# requires, not a workaround.
#
# Two quantities need no such rescaling: `vm`/`vmin`/`vmax` are already pu on `base_kv`,
# which is exactly what `ACBus.voltage_limits` (`x-unit-base`) wants, and `va`
# is already radians — PowerFlowFileParser converts PSS/E degrees to radians while
# parsing (`src/pm_io/data.jl`), so no conversion runs here either. `base_kv` itself is
# a natural quantity PowerModels never rebases.

# `PM_BUS_TYPE_NAMES` (definitions.jl) spells codes 1-4 the way `ACBus.bustype` does.
# PowerModels never emits code 5; the schema's fifth option, `"SLACK"`, is reached only
# through the `area_slack` override below, matching the oracle's `set_bustype!` call.

function _bustype_name(code::Integer)
    if !(1 <= code <= length(PM_BUS_TYPE_NAMES))
        throw(
            IS.DataFormatError(
                "unsupported PowerModels bus_type=$code; expected 1-$(length(PM_BUS_TYPE_NAMES))",
            ),
        )
    end
    return PM_BUS_TYPE_NAMES[code]
end

"""
Default bus name: the pm dict's own `"name"`, `bus_i`-suffixed only when names collide
across the file. Falls back to `source_id` for a bus with no `"name"` at all (the
Matpower path never carries one).
"""
function _default_bus_name(d::Dict, unique_names::Bool)
    if haskey(d, "name")
        if unique_names
            return strip(d["name"])
        end
        return string(strip(d["name"]), "_", d["bus_i"])
    end
    return strip(join(string.(d["source_id"]), "-"))
end

"""Whether every bus carrying a `"name"` in `bus_data` has a distinct one."""
function _unique_bus_names(bus_data)
    seen = Set{String}()
    for (_, d) in bus_data
        if !haskey(d, "name")
            continue
        end
        if d["name"] in seen
            return false
        end
        push!(seen, d["name"])
    end
    return true
end

"""
Whether PSS/E AREA DATA carries per-area metadata (name, slack bus, desired/tolerance
interchange) for the `Area` named `area_name`. A record matches when `get_area_name`
(the `area_name_formatter`) maps its area number to `area_name`.
"""
function _has_area_interchange(data::Dict, area_name::AbstractString, get_area_name)
    if get(data, "source_type", nothing) != "pti" || !haskey(data, "area_interchange")
        return false
    end
    for (_, area_data) in data["area_interchange"]
        if haskey(area_data, "area_number") &&
           get_area_name(area_data["area_number"]) == area_name
            return true
        end
    end
    return false
end

"""
PSS/E AREA DATA per-area metadata for the `Area` named `area_name`, in PSCB's own `ext`
shape. Call only after [`_has_area_interchange`](@ref) confirms a match exists.
"""
function _area_interchange_ext(data::Dict, area_name::AbstractString, get_area_name)
    for (_, area_data) in data["area_interchange"]
        if haskey(area_data, "area_number") &&
           get_area_name(area_data["area_number"]) == area_name
            return Dict{String, Any}(
                "ARNAME" => strip(get(area_data, "area_name", "")),
                "I" => string(get(area_data, "area_number", "")),
                "ISW" => string(get(area_data, "bus_number", "")),
                "PTOL" => get(area_data, "tol_interchange", ""),
            )
        end
    end
    error("_area_interchange_ext: no area_interchange record for area $area_name")
end

"""
PSS/E PDES (MW) of the AREA INTERCHANGE record for `area_name`. Call only after
[`_has_area_interchange`](@ref) confirms a match exists.
"""
function _area_pdes(data::Dict, area_name::AbstractString, get_area_name)
    for (_, area_data) in data["area_interchange"]
        if get_area_name(area_data["area_number"]) == area_name
            return Float64(area_data["net_interchange"])
        end
    end
    error("_area_pdes: no area_interchange record for area $area_name")
end

"""
Return the id of the named `Area`, creating it on first sight.

The peak stays at `PO.Area`'s own zero default: PSCB never back-fills an `Area`'s peak
from load data — only `LoadZone` does, via `read_loadzones!` — an asymmetry ported rather
than fixed.
"""
function _ensure_area!(
    sys::OpenAPISystem,
    data::Dict,
    name::AbstractString,
    get_area_name,
)
    reg = get_registry(sys)
    if has_id(reg, "Area", name)
        return get_id(reg, "Area", name)
    end
    area = stage(PC.Area)
    id = register!(reg, "Area", name)
    set_value!(area, :id, id)
    set_value!(area, :name, name)
    # Area has no device base; base_power records the system base.
    set_value!(area, :base_power, get_base_power(sys), "MVA")
    set_value!(area, :out_of_area_load_ids, Int[])
    has_interchange = _has_area_interchange(data, name, get_area_name)
    if has_interchange
        set_value!(
            area,
            :scheduled_net_interchange,
            _area_pdes(data, name, get_area_name),
            "MW",
        )
    else
        set_value!(area, :scheduled_net_interchange, nothing, "MW")
    end
    add_component!(sys, area)
    if has_interchange
        set_ext!(sys, id, _area_interchange_ext(data, name, get_area_name))
    end
    return id
end

"""
Sum `data["load"]`'s pd/qd/pi/qi/py/qy per bus zone, converting pm's system per-unit
values to MW/MVAr. Mirrors `read_loadzones!`'s `load_zone_map`.
"""
function _zone_peak_loads(data::Dict, base_power::Float64)
    per_unit_peaks = Dict{Int, Tuple{Float64, Float64}}()
    for load in values(get(data, "load", Dict{String, Any}()))
        zone = data["bus"][load["load_bus"]]["zone"]
        active, reactive = get(per_unit_peaks, zone, (0.0, 0.0))
        active +=
            load["pd"] + get(load, "pi", 0.0) + get(load, "py", 0.0)
        reactive +=
            load["qd"] + get(load, "qi", 0.0) + get(load, "qy", 0.0)
        per_unit_peaks[zone] = (active, reactive)
    end
    return Dict(
        zone => (active * base_power, reactive * base_power) for
        (zone, (active, reactive)) in per_unit_peaks
    )
end

"""
Create one `LoadZone` per distinct bus zone, with the summed bus load as its peak.

Runs before [`read_bus!`](@ref), which resolves each bus's zone to this id.
"""
function read_loadzones!(sys::OpenAPISystem, data::Dict; kwargs...)
    reg = get_registry(sys)
    zones = sort!(collect(Set(b["zone"] for b in values(data["bus"]))))
    peaks = _zone_peak_loads(data, get_base_power(sys))
    _get_name = get(kwargs, :loadzone_name_formatter, string)
    for zone in zones
        name = _get_name(zone)
        active, reactive = get(peaks, zone, (0.0, 0.0))
        load_zone = stage(PC.LoadZone)
        set_value!(load_zone, :id, register!(reg, "LoadZone", name))
        set_value!(load_zone, :name, name)
        set_value!(load_zone, :peak_active_power, active, "MW")
        set_value!(load_zone, :peak_reactive_power, reactive, "MVAr")
        # LoadZone has no device base; base_power records the system base.
        set_value!(load_zone, :base_power, get_base_power(sys), "MVA")
        add_component!(sys, load_zone)
    end
    return
end

"""
Record `value` as the voltage setpoint (pu on the bus base) of bus `number`, for the device
`source`. A second device that asks for a different value keeps the first and warns.
"""
function _add_voltage_setpoint!(
    setpoints::Dict{Int, Float64},
    number::Int,
    value::Real,
    source::AbstractString,
)
    if !haskey(setpoints, number)
        setpoints[number] = Float64(value)
    elseif !isapprox(setpoints[number], value; atol = 1e-6)
        @warn "$source regulates bus $number to $value pu, but the setpoint is already $(setpoints[number]) pu; keeping $(setpoints[number])"
    end
    return
end

"""
Bus number that receives a device's voltage setpoint: `remote` when it is a bus of the case,
else `own`. Mirrors `_remote_regulated_bus`, which already warns once per device.
"""
function _setpoint_bus(bus_types::Dict{Int, Int}, remote::Int, own::Int)
    if iszero(remote) || !haskey(bus_types, remote)
        return own
    end
    return remote
end

# PSS/E WMOD 2 (fixed Q from WPF) and 3 (fixed power factor) renewables leave the bus voltage
# floating. MATPOWER generators carry no `m_control_mode` and regulate.
const _NON_REGULATING_MACHINE_MODES = (2, 3)

function _regulates_voltage(gen::Dict)
    return !(Int(get(gen, "m_control_mode", 0)) in _NON_REGULATING_MACHINE_MODES)
end

function _bus_types(data::Dict)
    return Dict{Int, Int}(
        Int(d["bus_i"]) => Int(d["bus_type"]) for d in values(data["bus"])
    )
end

function _gen_regulates_voltage(bus_types::Dict{Int, Int}, gen::Dict)
    return Bool(gen["gen_status"]) && get(bus_types, Int(gen["gen_bus"]), 1) in (2, 3) &&
           _regulates_voltage(gen)
end

"""
Record the AC voltage setpoint of each converter of `vscline` that is under AC voltage
control, on `regulated_bus_number_from`/`_to` or else on the converter's terminal bus. A bus
that `decided` already holds is left alone and raises no warning.
"""
function _add_vsc_voltage_setpoints!(
    setpoints::Dict{Int, Float64},
    bus_types::Dict{Int, Int},
    vscline::Dict,
    decided::Dict{Int, Float64},
)
    for (side, terminal) in (("from", "f_bus"), ("to", "t_bus"))
        if vscline["ac_voltage_control_$side"]
            target = _setpoint_bus(
                bus_types, Int(get(vscline, "regulated_bus_number_$side", 0)),
                Int(vscline[terminal]),
            )
            if !haskey(decided, target)
                _add_voltage_setpoint!(
                    setpoints, target, vscline["ac_setpoint_$side"],
                    "VSC converter ($side) of VSC line $(vscline["index"])",
                )
            end
        end
    end
    return
end

"""
`ACBus.voltage_setpoint` by bus number: the target of every device that regulates the bus,
at the bus or from a remote terminal. The schema removed the device-level setpoints
(generator `VS`, FACTS `VSET`, VSC AC voltage setpoint), so each lands here.

- A generator regulates when it is in service, its own bus is PV or slack, and its machine
  control mode (`m_control_mode`, PSS/E WMOD) is not 2 or 3. It regulates
  `regulated_bus_number`, or its own bus for `0`, to `vg`.
- A FACTS device in normal mode regulates `regulated_bus_number`, or its sending end bus, to
  `voltage_setpoint`.
- A VSC converter under AC voltage control regulates `regulated_bus_number_from`/`_to`, or
  its terminal bus, to its setpoint.
- An out-of-service VSC line sets only a bus that no in-service device set. In-service
  devices take precedence without a warning. Out-of-service generators and FACTS devices
  set nothing.

The parser resolves each regulated bus number, PSS/E `NREG` included, to the node-bus the
device regulates (see `_nb_regulated_bus`).

A regulated bus number that is not a bus of the case falls back to the device's own bus, as
the component builders do.
"""
function _bus_voltage_setpoints(data::Dict)
    setpoints = Dict{Int, Float64}()
    bus_types = _bus_types(data)
    for (_, d) in _sorted_pm_entries(get(data, "gen", Dict{String, Any}()))
        gen_bus = Int(d["gen_bus"])
        if !_gen_regulates_voltage(bus_types, d)
            continue
        end
        target = _setpoint_bus(
            bus_types, Int(get(d, "regulated_bus_number", 0)), gen_bus,
        )
        _add_voltage_setpoint!(setpoints, target, d["vg"], "generator at bus $gen_bus")
    end
    for (_, d) in _sorted_pm_entries(get(data, "facts", Dict{String, Any}()))
        if !Bool(d["available"]) || _facts_control_mode(Int(d["control_mode"])) != "NML"
            continue
        end
        target = _setpoint_bus(
            bus_types, Int(get(d, "regulated_bus_number", 0)), Int(d["bus"]),
        )
        _add_voltage_setpoint!(
            setpoints,
            target,
            d["voltage_setpoint"],
            "FACTS device at bus $(d["bus"])",
        )
    end
    vsc_lines = _sorted_pm_entries(get(data, "vscline", Dict{String, Any}()))
    none_decided = Dict{Int, Float64}()
    for (_, d) in vsc_lines
        if Bool(d["available"])
            _add_vsc_voltage_setpoints!(setpoints, bus_types, d, none_decided)
        end
    end
    # An out-of-service VSC line is still written with AC_VOLTAGE control, and PowerSystems
    # requires its regulated bus to carry the target.
    out_of_service_setpoints = Dict{Int, Float64}()
    for (_, d) in vsc_lines
        if !Bool(d["available"])
            _add_vsc_voltage_setpoints!(out_of_service_setpoints, bus_types, d, setpoints)
        end
    end
    return merge!(setpoints, out_of_service_setpoints)
end

"""
Create an `ACBus` per pm dict bus row.

Every bus resolves its `Area` (created lazily here, per the oracle) and its `LoadZone`
(created by [`read_loadzones!`](@ref), which must run first) to an id. Iterates the pm
dict in bus-number order so id assignment — and therefore the emitted document — is
deterministic regardless of `Dict` iteration order.
"""
function read_bus!(sys::OpenAPISystem, rec::RecordedOutputs, data::Dict; kwargs...)
    reg = get_registry(sys)
    bus_data = sort(collect(data["bus"]); by = first)
    unique_names = _unique_bus_names(bus_data)
    default_naming = d -> _default_bus_name(d, unique_names)
    _get_bus_name = get(kwargs, :bus_name_formatter, default_naming)
    _get_area_name = get(kwargs, :area_name_formatter, string)
    _get_zone_name = get(kwargs, :loadzone_name_formatter, string)

    voltage_setpoints = _bus_voltage_setpoints(data)

    for (bus_key, d) in bus_data
        name = strip(_get_bus_name(d))
        number = Int(d["bus_i"])
        area_id = _ensure_area!(sys, data, _get_area_name(d["area"]), _get_area_name)
        zone_id = get_id(reg, "LoadZone", _get_zone_name(d["zone"]))

        bus = stage(PC.ACBus)
        bus_id = register_bus!(reg, number, name)
        set_value!(bus, :id, bus_id)
        record_output!(
            rec, "PowerFlowVoltageMagnitude", "ACBus", bus_id, name, d["vm"])
        record_output!(rec, "PowerFlowVoltageAngle", "ACBus", bus_id, name, d["va"])
        record_source!(reg, "bus", bus_key)
        set_value!(bus, :number, number)
        set_value!(bus, :name, name)
        set_value!(bus, :available, Bool(get(d, "bus_status", true)))
        set_value!(bus, :bustype, _bustype_name(Int(d["bus_type"])))
        set_value!(bus, :area, area_id)
        set_value!(bus, :load_zone, zone_id)
        set_value!(bus, :base_voltage, d["base_kv"], "kV")
        if haskey(voltage_setpoints, number)
            set_value!(bus, :voltage_setpoint, voltage_setpoints[number], "pu")
        else
            set_value!(bus, :voltage_setpoint, nothing, "pu")
        end
        set_value!(bus, :voltage_limits, (min = d["vmin"], max = d["vmax"]), "pu")

        # PSS/E's extended-bus-number slack convention (ISW), mapped onto "area_slack"
        # while parsing; overrides whatever bus_type said, matching the oracle. Must be
        # staged before add_component! materializes the bus — components are immutable
        # once built, so a later set_value! would no longer reach the stored copy.
        if get(d, "area_slack", false)
            set_value!(bus, :bustype, "SLACK")
        end
        add_component!(sys, bus)
        set_component_ext!(sys, bus, get(d, "ext", Dict{String, Any}()))
    end
    return
end

"""
Return the id of the `Arc` between two bus ids, creating it on first sight.

Parallel circuits (PSS/E allows several `CKT`s on one bus pair) share one arc.
"""
function add_arc!(sys::OpenAPISystem, from_id::Int, to_id::Int)
    id, created = arc_id!(get_registry(sys), from_id, to_id)
    if created
        arc = stage(PC.Arc)
        set_value!(arc, :id, id)
        set_value!(arc, :from_id, from_id)
        set_value!(arc, :to_id, to_id)
        add_component!(sys, arc)
    end
    return id
end
