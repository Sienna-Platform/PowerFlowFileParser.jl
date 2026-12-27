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

const _RegulatedVoltage =
    @NamedTuple{value::Float64, source::String, has_reactive_range::Bool}

"""
Record `value` as the voltage setpoint (pu on the bus base) of bus `number`, for the device
`source`, which has a reactive power range when `has_reactive_range`. When the bus already
holds a different value, compared as parsed with no tolerance, it keeps the held one unless
the held device has no reactive power range and `source` has one. Each such disagreement logs
a warning that names both devices, both values and the value kept.
"""
function _add_voltage_setpoint!(
    setpoints::Dict{Int, _RegulatedVoltage},
    number::Int,
    value::Real,
    source::String,
    has_reactive_range::Bool,
)
    requested = (
        value = Float64(value), source = source, has_reactive_range = has_reactive_range,
    )
    if !haskey(setpoints, number)
        setpoints[number] = requested
        return
    end
    held = setpoints[number]
    if held.value == requested.value
        return
    end
    kept = held
    if !held.has_reactive_range && has_reactive_range
        kept = requested
    end
    @warn "Bus $number is regulated to two different voltages: " *
          "$(held.source) asks for $(held.value) pu, " *
          "$source asks for $(requested.value) pu; keeping $(kept.value) pu"
    setpoints[number] = kept
    return
end

"""
How an error names a device that can regulate a bus voltage: its kind, name and bus.
"""
function _regulating_device_label(kind::String, d::Dict, bus::Int)
    return "$kind '$(strip(_get_pm_dict_name(d)))' at bus $bus"
end

"""
Bus number that receives the voltage setpoint of `device`, at bus `own`: `regulated_bus`, or
`own` when it is `0`. A nonzero `regulated_bus` that is not a bus of the case throws an
`IS.DataFormatError` naming the device.
"""
function _setpoint_bus(
    bus_types::Dict{Int, Int},
    regulated_bus::Int,
    own::Int,
    device::String,
)
    if iszero(regulated_bus)
        return own
    end
    if !haskey(bus_types, regulated_bus)
        throw(
            IS.DataFormatError(
                "$device regulates bus $regulated_bus, which is not a bus of the case",
            ),
        )
    end
    return regulated_bus
end

"""
Record the voltage setpoint `value` of a device of `kind` at `bus` on the bus it regulates.
A voltage conflict names the device by its `_regulating_device_label` and that bus.
"""
function _add_device_voltage_setpoint!(
    setpoints::Dict{Int, _RegulatedVoltage},
    bus_types::Dict{Int, Int},
    kind::String,
    d::Dict,
    bus::Int,
    regulated_bus::Int,
    value::Real,
    has_reactive_range::Bool,
)
    device = _regulating_device_label(kind, d, bus)
    target = _setpoint_bus(bus_types, regulated_bus, bus, device)
    _add_voltage_setpoint!(
        setpoints, target, value, "$device (regulated bus $target)", has_reactive_range,
    )
    return
end

# PSS/E WMOD 2 (fixed Q from WPF) and 3 (fixed power factor) renewables leave the bus voltage
# floating. MATPOWER generators carry no `m_control_mode`.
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

function _gen_at_swing_bus(bus_types::Dict{Int, Int}, gen::Dict)
    return Bool(gen["gen_status"]) && get(bus_types, Int(gen["gen_bus"]), 1) == 3
end

function _gen_has_reactive_range(gen::Dict)
    return gen["qmax"] > gen["qmin"]
end

"""
Record the AC voltage setpoint of each converter of the out-of-service `vscline` that is under
AC voltage control, on `regulated_bus_number_from`/`_to` or else on the converter's terminal
bus, unless `in_service` already holds that bus. A regulated bus that is not a bus of the case
gives the terminal bus. A second line that asks `fallback` for a
different value keeps the first and warns.
"""
function _add_out_of_service_vsc_setpoints!(
    fallback::Dict{Int, Float64},
    in_service::Dict{Int, _RegulatedVoltage},
    bus_types::Dict{Int, Int},
    d::Dict,
)
    for (side, terminal) in (("from", "f_bus"), ("to", "t_bus"))
        if !d["ac_voltage_control_$side"]
            continue
        end
        regulated = Int(get(d, "regulated_bus_number_$side", 0))
        target = Int(d[terminal])
        if haskey(bus_types, regulated)
            target = regulated
        end
        value = Float64(d["ac_setpoint_$side"])
        if haskey(in_service, target)
            continue
        elseif !haskey(fallback, target)
            fallback[target] = value
        elseif !isapprox(fallback[target], value; atol = 1e-6)
            @warn "VSC converter ($side) of VSC line $(d["index"]) regulates bus $target to $value pu, but the setpoint is already $(fallback[target]) pu; keeping $(fallback[target])"
        end
    end
    return
end

"""
`ACBus.voltage_setpoint` by bus number: the target of every device that regulates the bus,
at the bus or from a remote terminal. The schema removed the device-level setpoints
(generator `VS`, FACTS `VSET`, VSC AC voltage setpoint), so each lands here.

- A generator regulates when it is in service, its own bus is PV or slack, and its machine
  control mode (`m_control_mode`, PSS/E WMOD) is not 2 or 3. Its reactive power limits play
  no part in whether it regulates: whether they are enforced is the power flow's choice. It
  regulates `regulated_bus_number`, or its own bus for `0`, to `vg`.
- A FACTS device in normal mode regulates `regulated_bus_number`, or its sending end bus, to
  `voltage_setpoint`.
- A VSC converter under AC voltage control regulates `regulated_bus_number_from`/`_to`, or
  its terminal bus, to its setpoint.
- An out-of-service VSC line sets only a bus that no in-service device set. In-service
  devices take precedence without a warning. Out-of-service generators and FACTS devices
  set nothing.

The parser resolves each regulated bus number, PSS/E `NREG` included, to the node-bus the
device regulates (see `_nb_regulated_bus`).

An in-service device that writes a setpoint and names a regulated bus that is not a bus of the
case throws an `IS.DataFormatError` (see `_setpoint_bus`). Every other device keeps the warning
and the own bus of `_remote_regulated_bus` when it is built.
A remote target takes the setpoint whatever its type and whatever its own machines regulate.
When devices ask one bus for different values, the bus keeps the value of the first device
with a reactive power range, or of the first device when none has one, and each disagreement
logs a warning (see `_add_voltage_setpoint!`). Devices come in the order generators, FACTS
devices, VSC converters, each by index. A generator has a reactive power range when `qmax`
exceeds `qmin`; FACTS devices and VSC converters always have one.
"""
function _bus_voltage_setpoints(data::Dict)
    setpoints = Dict{Int, _RegulatedVoltage}()
    bus_types = _bus_types(data)
    for (_, d) in _sorted_pm_entries(get(data, "gen", Dict{String, Any}()))
        if !_gen_regulates_voltage(bus_types, d)
            continue
        end
        _add_device_voltage_setpoint!(
            setpoints, bus_types, "generator", d, Int(d["gen_bus"]),
            Int(get(d, "regulated_bus_number", 0)), d["vg"], _gen_has_reactive_range(d),
        )
    end
    for (_, d) in _sorted_pm_entries(get(data, "facts", Dict{String, Any}()))
        if !Bool(d["available"]) || _facts_control_mode(Int(d["control_mode"])) != "NML"
            continue
        end
        _add_device_voltage_setpoint!(
            setpoints, bus_types, "FACTS device", d, Int(d["bus"]),
            Int(get(d, "regulated_bus_number", 0)), d["voltage_setpoint"], true,
        )
    end
    vsc_lines = _sorted_pm_entries(get(data, "vscline", Dict{String, Any}()))
    for (_, d) in vsc_lines
        if !Bool(d["available"])
            continue
        end
        for (side, terminal) in (("from", "f_bus"), ("to", "t_bus"))
            if !d["ac_voltage_control_$side"]
                continue
            end
            _add_device_voltage_setpoint!(
                setpoints, bus_types, "$side converter of VSC line", d, Int(d[terminal]),
                Int(get(d, "regulated_bus_number_$side", 0)), d["ac_setpoint_$side"], true,
            )
        end
    end
    # An out-of-service VSC line is still written with AC_VOLTAGE control, and PowerSystems
    # requires its regulated bus to carry the target.
    out_of_service = Dict{Int, Float64}()
    for (_, d) in vsc_lines
        if !Bool(d["available"])
            _add_out_of_service_vsc_setpoints!(out_of_service, setpoints, bus_types, d)
        end
    end
    result = Dict{Int, Float64}(number => held.value for (number, held) in setpoints)
    return merge!(result, out_of_service)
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
    file_voltage_buses = Int[]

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
        elseif Int(d["bus_type"]) in (PM_BUS_TYPE_PV, PM_BUS_TYPE_REF)
            set_value!(bus, :voltage_setpoint, d["vm"], "pu")
            push!(file_voltage_buses, number)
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
    if !isempty(file_voltage_buses)
        @info "$(length(file_voltage_buses)) PV or REF buses have no voltage target from a \
               device and take the bus voltage (VM) of the file. First buses: \
               $(join(first(file_voltage_buses, 10), ", "))"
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
