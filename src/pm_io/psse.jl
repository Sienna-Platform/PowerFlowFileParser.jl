# Parse PSS(R)E data from PTI file into PowerModels data format
"""
    _init_bus!(bus, id)

Initializes a `bus` of id `id` with default values given in the PSS(R)E
specification.
"""
function _init_bus!(bus::Dict{String, Any}, id::Int)
    bus["bus_i"] = id
    bus["bus_type"] = PM_BUS_TYPE_PQ
    bus["area"] = 1
    bus["vm"] = 1.0
    bus["va"] = 0.0
    bus["base_kv"] = 1.0
    bus["zone"] = 1
    bus["name"] = "            "
    bus["vmax"] = 1.1
    bus["vmin"] = 0.9
    bus["index"] = id
    return
end

function _find_bus_value(bus_i::Int, field::String, pm_bus_data::Array)
    for bus in pm_bus_data
        if bus["index"] == bus_i
            return bus[field]
        end
    end
    @info("Could not find bus $bus_i, returning 0 for field $field")
    return 0
end

function _find_bus_value(bus_i::Int, field::String, pm_bus_data::Dict)
    if !haskey(pm_bus_data, bus_i)
        @info("Could not find bus $bus_i, returning 0 for field $field")
        return 0
    else
        return pm_bus_data[bus_i][field]
    end
end

"""
    _get_bus_value(bus_i, field, pm_data)

Returns the value of `field` of `bus_i` from the PowerModels data. Requires
"bus" Dict to already be populated.
"""
function _get_bus_value(bus_i::Int, field::String, pm_data::Dict{String, Any})
    return _find_bus_value(bus_i, field, pm_data["bus"])
end

"""
    _find_max_bus_id(pm_data)

Returns the maximum bus id in `pm_data`
"""
function _find_max_bus_id(pm_data::Dict)::Int
    max_id = 0
    for bus in values(pm_data["bus"])
        if bus["index"] > max_id && !endswith(bus["name"], "starbus")
            max_id = bus["index"]
        end
    end

    return max_id
end

"""
    create_starbus(pm_data, transformer)

Creates a starbus from a given three-winding `transformer`. "source_id" is given
by `["bus_i", "name", "I", "J", "K", "CKT"]` where "bus_i" and "name" are the
modified names for the starbus, and "I", "J", "K" and "CKT" come from the
originating transformer, in the PSS(R)E transformer specification.
"""
function _create_starbus_from_transformer(
    pm_data::Dict,
    transformer::Dict,
    starbus_id::Int,
)::Dict
    starbus = Dict{String, Any}()

    _init_bus!(starbus, starbus_id)

    starbus["name"] = "starbus_$(transformer["I"])_$(transformer["J"])_$(transformer["K"])_$(strip(transformer["CKT"]))"

    bus_type = 1
    starbus["vm"] = transformer["VMSTAR"]
    starbus["va"] = transformer["ANSTAR"]
    starbus["bus_type"] = bus_type
    if transformer["STAT"] != 0
        starbus["bus_status"] = true
    else
        starbus["bus_status"] = false
    end
    starbus["area"] = _get_bus_value(transformer["I"], "area", pm_data)
    starbus["zone"] = _get_bus_value(transformer["I"], "zone", pm_data)
    starbus["hidden"] = true
    starbus["source_id"] = push!(
        ["transformer", starbus["bus_i"], starbus["name"]],
        transformer["I"],
        transformer["J"],
        transformer["K"],
        transformer["CKT"],
    )

    return starbus
end

"Imports remaining top level component lists from `data_in` into `data_out`, excluding keys in `exclude`"
function _import_remaining_comps!(data_out::Dict, data_in::Dict; exclude = [])
    for (comp_class, v) in data_in
        if !(comp_class in exclude)
            comps_out = Dict{String, Any}()

            if isa(v, Array)
                for (n, item) in enumerate(v)
                    if isa(item, Dict)
                        comp_out = Dict{String, Any}()
                        _import_remaining_keys!(comp_out, item)
                        if !("index" in keys(item))
                            comp_out["index"] = n
                        end
                        comps_out["$(n)"] = comp_out
                    else
                        @error("psse data parsing error, please post an issue")
                    end
                end
            elseif isa(v, Dict)
                comps_out = Dict{String, Any}()
                _import_remaining_keys!(comps_out, v)
            else
                @error("psse data parsing error, please post an issue")
            end

            data_out[lowercase(comp_class)] = comps_out
        end
    end
end

# PSS/E bookkeeping on transformer record 1 that no Sienna model reads, kept so the PSS/E
# exporter writes it back. A version that lacks a field (VECGRP in v30, ZCOD before v35)
# leaves it out, and the exporter writes the PSS/E default.
const TRANSFORMER_PSSE_METADATA_KEYS = ("NMETR", "VECGRP", "ZCOD")

function _import_transformer_psse_metadata!(ext::Dict{String, Any}, transformer::Dict)
    for key in TRANSFORMER_PSSE_METADATA_KEYS
        if haskey(transformer, key)
            ext[key] = transformer[key]
        end
    end
    return
end

function _import_three_winding_metered_ends!(
    ext::Dict{String, Any},
    transformer::Dict,
    identity::Tuple,
)
    nmetr = transformer["NMETR"]
    if nmetr in (1, 2, 3)
        for (winding, name) in enumerate(("primary", "secondary", "tertiary"))
            ext["metered_end_$name"] = winding == nmetr ? "to" : "from"
        end
        return
    end
    throw(
        DataFormatError(
            "Three-winding transformer $(_transformer_identity_label(identity)) " *
            "circuit '$(identity[4])' has NMETR=$nmetr; expected 1, 2, or 3",
        ),
    )
end

# MET: 1 or less is the from bus, 2 or more is the to bus.
function _metered_end(met::Real)
    if met <= 1
        return "from"
    end
    return "to"
end

# A blank field of a switch record stays text. The default is the from bus.
_metered_end(::AbstractString) = "from"

"Imports remaining keys from a source component into detestation component, excluding keys in `exclude`"
function _import_remaining_keys!(comp_dest::Dict, comp_src::Dict; exclude = [])
    for (k, v) in comp_src
        if !(k in exclude)
            key = lowercase(k)
            if !haskey(comp_dest, key)
                comp_dest[key] = v
            else
                if key != "index"
                    @warn("duplicate key $(key), please post an issue")
                end
            end
        end
    end
end

"""
    _psse2pm_branch!(pm_data, pti_data)

Parses PSS(R)E-style Branch data into a PowerModels-style Dict. "source_id" is
given by `["I", "J", "CKT"]` in PSS(R)E Branch specification.
"""
function _psse2pm_branch!(pm_data::Dict, pti_data::Dict, import_all::Bool, nb)
    @info "Parsing PSS(R)E Branch data into a PowerModels Dict..."
    pm_data["branch"] = []
    if haskey(pti_data, "BRANCH")
        for branch in pti_data["BRANCH"]
            if !haskey(branch, "I") || !haskey(branch, "J")
                @error "Bus Data Incomplete for $(branch). Skipping branch creation"
                continue
            end
            if first(branch["CKT"]) != '@' && first(branch["CKT"]) != '*'
                sub_data = Dict{String, Any}()
                from_bus_number = abs(pop!(branch, "I"))
                signed_to_bus_number = pop!(branch, "J")
                to_bus_number = abs(signed_to_bus_number)
                ckt = branch["CKT"]
                sub_data["f_bus"] =
                    _nb_target(
                        nb,
                        from_bus_number,
                        _BRANCH_TERMINAL_TYPES,
                        to_bus_number,
                        ckt,
                    )
                sub_data["t_bus"] =
                    _nb_target(
                        nb,
                        to_bus_number,
                        _BRANCH_TERMINAL_TYPES,
                        from_bus_number,
                        ckt,
                    )
                bus_from = pm_data["bus"][sub_data["f_bus"]]
                sub_data["base_voltage_from"] = bus_from["base_kv"]
                bus_to = pm_data["bus"][sub_data["t_bus"]]
                sub_data["base_voltage_to"] = bus_to["base_kv"]
                if pm_data["has_isolated_type_buses"]
                    if !(
                        bus_from["bus_type"] == PM_BUS_TYPE_ISOLATED ||
                        bus_to["bus_type"] == PM_BUS_TYPE_ISOLATED
                    )
                        push!(pm_data["connected_buses"], sub_data["f_bus"])
                        push!(pm_data["connected_buses"], sub_data["t_bus"])
                    end
                end
                sub_data["br_r"] = pop!(branch, "R")
                sub_data["br_x"] = pop!(branch, "X")
                sub_data["g_fr"] = pop!(branch, "GI")
                # Evenly split the susceptance between the `from` and `to` ends
                sub_data["b_fr"] = (branch["B"] / 2) + pop!(branch, "BI")
                sub_data["g_to"] = pop!(branch, "GJ")
                sub_data["b_to"] = (branch["B"] / 2) + pop!(branch, "BJ")

                sub_data["ext"] = Dict{String, Any}(
                    "LEN" => pop!(branch, "LEN"),
                )
                if haskey(branch, "MET")
                    sub_data["ext"]["metered_end"] = _metered_end(branch["MET"])
                else
                    sub_data["ext"]["metered_end"] =
                        if signed_to_bus_number < 0
                            "to"
                        else
                            "from"
                        end
                end
                # Records from v34 on carry a NAME; it is kept verbatim, like a transformer's.
                if haskey(branch, "NAME")
                    sub_data["ext"]["psse_name"] = pop!(branch, "NAME")
                end

                if pm_data["source_version"] ∈ PSSE_LEGACY_RATING_VERSIONS
                    sub_data["rate_a"] = pop!(branch, "RATEA")
                    sub_data["rate_b"] = pop!(branch, "RATEB")
                    sub_data["rate_c"] = pop!(branch, "RATEC")
                elseif pm_data["source_version"] ∈ PSSE_TWELVE_RATING_VERSIONS
                    sub_data["rate_a"] = pop!(branch, "RATE1")
                    sub_data["rate_b"] = pop!(branch, "RATE2")
                    sub_data["rate_c"] = pop!(branch, "RATE3")

                    for i in 4:12
                        rate_key = "RATE$i"
                        if haskey(branch, rate_key)
                            sub_data["ext"][rate_key] = pop!(branch, rate_key)
                        end
                    end
                else
                    error(
                        "Unsupported PSS(R)E source version: $(pm_data["source_version"])",
                    )
                end

                sub_data["tap"] = 1.0
                sub_data["shift"] = 0.0
                sub_data["br_status"] = pop!(branch, "ST")
                sub_data["angmin"] = 0.0
                sub_data["angmax"] = 0.0
                sub_data["transformer"] = false

                # The PSS(R)E identity of the record, so it stays keyed on the bus
                # numbers the RAW file declared even when routed to node-buses.
                sub_data["source_id"] =
                    ["branch", from_bus_number, to_bus_number, pop!(branch, "CKT")]
                sub_data["index"] = length(pm_data["branch"]) + 1

                if import_all
                    _import_remaining_keys!(sub_data, branch; exclude = ["B", "BI", "BJ"])
                end

                if sub_data["rate_a"] == 0.0
                    delete!(sub_data, "rate_a")
                end
                if sub_data["rate_b"] == 0.0
                    delete!(sub_data, "rate_b")
                end
                if sub_data["rate_c"] == 0.0
                    delete!(sub_data, "rate_c")
                end
                branch_isolated_bus_modifications!(pm_data, sub_data)
                push!(pm_data["branch"], sub_data)
            else
                from_bus = branch["I"]
                to_bus = branch["J"]
                ckt = branch["CKT"]
                @info "Branch $from_bus -> $to_bus with CKT=$ckt will be parsed as DiscreteControlledACBranch"
            end
        end
    end
    return
end

"""
Salvage line-connected shunts from a BRANCH record that is really a switching
device (CKT prefixed `@` or `*`), emitting each non-zero end as its own shunt.

A System Switching Device carries only a reactance below the zero-impedance
threshold — the RAW record has no GI/BI/GJ/BJ columns at all, and a breaker or
disconnect has no line-connected reactor or capacitor to describe. So a
switching-device row carrying non-zero line shunts is malformed input. Dropping
it would silently lose admittance, and keeping it on the switching device would
model a shunt hanging off a breaker, so the admittance is relocated to the bus
at the end it was declared on and the caller is warned.

GI/BI/GJ/BJ are entered in pu **on the system base**: a BRANCH record declares no
MVA base of its own, unlike a transformer winding which carries SBASE1-2 and
friends, so SBASE is the only base available to interpret them against. A FIXED
SHUNT's GL/BL are MW/MVAr at unity voltage instead, and `_make_per_unit!`
divides every shunt `gs`/`bs` by the case base. Scaling by `baseMVA` here puts
the value on the same footing as every other shunt, so that division lands back
on the system-base pu value the RAW declared.

The status is taken from the device's ST because the RAW defines these shunts as
"connected to and switched with the line": the admittance is only in service
when the device it was declared on is.
"""
function _switching_device_line_shunts!(pm_data::Dict, branch::Dict, nb)
    ckt = branch["CKT"]
    # A negative terminal bus number marks the metered end; the bus is its magnitude.
    from_bus = abs(branch["I"])
    to_bus = abs(branch["J"])
    ends = (
        ("I", from_bus, to_bus, get(branch, "GI", 0.0), get(branch, "BI", 0.0)),
        ("J", to_bus, from_bus, get(branch, "GJ", 0.0), get(branch, "BJ", 0.0)),
    )
    for (label, bus_number, other_bus, gs, bs) in ends
        if iszero(gs) && iszero(bs)
            continue
        end
        @warn(
            "Switching device $from_bus -> $to_bus with CKT=$ckt declares a " *
            "line-connected shunt at its $label end (G=$gs, B=$bs). A switching " *
            "device has no line shunt, so this admittance is being parsed as a " *
            "shunt at bus $bus_number instead of being attached to the " *
            "DiscreteControlledACBranch. Verify the source data: a branch with " *
            "real line shunts is a transmission line, not a breaker or switch."
        )
        if !haskey(pm_data, "shunt")
            pm_data["shunt"] = []
        end
        shunt_data = Dict{String, Any}()
        # Same terminal lookup the branch itself uses, so under a node-breaker
        # model the shunt lands on the node the switching device attaches to.
        shunt_data["shunt_bus"] =
            _nb_target(nb, bus_number, _BRANCH_TERMINAL_TYPES, other_bus, ckt)
        mva_base = pm_data["baseMVA"]
        shunt_data["gs"] = gs * mva_base
        shunt_data["bs"] = bs * mva_base
        shunt_data["status"] = get(branch, "ST", 1)
        shunt_data["source_id"] = ["branch shunt", from_bus, to_bus, ckt, label]
        shunt_data["index"] = length(pm_data["shunt"]) + 1
        push!(pm_data["shunt"], shunt_data)
    end
    return
end

function branch_isolated_bus_modifications!(pm_data::Dict, branch_data::Dict)
    bus_data = pm_data["bus"]
    from_bus_no = branch_data["f_bus"]
    to_bus_no = branch_data["t_bus"]
    if !haskey(bus_data, from_bus_no) || !haskey(bus_data, to_bus_no)
        @warn "Branch between buses $(from_bus_no) and $(to_bus_no) references a bus not present in the BUS data. Skipping isolated-bus check."
        return
    end
    from_bus = bus_data[from_bus_no]
    to_bus = bus_data[to_bus_no]

    status_field = haskey(branch_data, "br_status") ? "br_status" : "state"
    if (
        from_bus["bus_type"] == PM_BUS_TYPE_ISOLATED ||
        to_bus["bus_type"] == PM_BUS_TYPE_ISOLATED
    ) &&
       branch_data[status_field] == 1
        @warn "Branch connected between buses $(from_bus_no) -> $(to_bus_no) is connected to an isolated bus. Setting branch status to 0."
        branch_data[status_field] = 0
    end
    if from_bus["bus_type"] == PM_BUS_TYPE_ISOLATED
        push!(pm_data["candidate_isolated_to_pq_buses"], from_bus_no)
    end
    if to_bus["bus_type"] == PM_BUS_TYPE_ISOLATED
        push!(pm_data["candidate_isolated_to_pq_buses"], to_bus_no)
    end
    return
end

function transformer3W_isolated_bus_modifications!(pm_data::Dict, branch_data::Dict)
    bus_data = pm_data["bus"]
    primary_bus_number = branch_data["bus_primary"]
    secondary_bus_number = branch_data["bus_secondary"]
    tertiary_bus_number = branch_data["bus_tertiary"]
    primary_bus = bus_data[primary_bus_number]
    secondary_bus = bus_data[secondary_bus_number]
    tertiary_bus = bus_data[tertiary_bus_number]
    if branch_data["available"] == 1
        if primary_bus["bus_type"] == PM_BUS_TYPE_ISOLATED
            branch_data["available_primary"] = 0
            @warn "Three winding transformer primary bus $(primary_bus_number) is isolated. Setting primary winding status to 0."
        end
        if secondary_bus["bus_type"] == PM_BUS_TYPE_ISOLATED
            branch_data["available_secondary"] = 0
            @warn "Three winding transformer secondary bus $(secondary_bus_number) is isolated. Setting secondary winding status to 0."
        end
        if tertiary_bus["bus_type"] == PM_BUS_TYPE_ISOLATED
            branch_data["available_tertiary"] = 0
            @warn "Three winding transformer tertiary bus $(tertiary_bus_number) is isolated. Setting tertiary winding status to 0."
        end
        if (
            branch_data["available_primary"] == 0 &&
            branch_data["available_secondary"] == 0 &&
            branch_data["available_tertiary"] == 0
        )
            branch_data["available"] = 0
            @warn "All three windings are unavailable. Setting overall transformer availability to 0"
        end
    end
    if primary_bus["bus_type"] == PM_BUS_TYPE_ISOLATED
        push!(pm_data["candidate_isolated_to_pq_buses"], primary_bus_number)
    end
    if secondary_bus["bus_type"] == PM_BUS_TYPE_ISOLATED
        push!(pm_data["candidate_isolated_to_pq_buses"], secondary_bus_number)
    end
    if tertiary_bus["bus_type"] == PM_BUS_TYPE_ISOLATED
        push!(pm_data["candidate_isolated_to_pq_buses"], tertiary_bus_number)
    end
    return
end

"""
    _is_synch_condenser(sub_data, pm_data)

Returns `true` if the generator described by `sub_data` and `pm_data` meets the criteria
for a synchronous condenser. `control_bus` is the bus number the RAW file attaches the
machine to, which carries the declared voltage-control type; a node-bus the machine is
routed to only receives that type once every machine has been parsed.
"""
function _is_synch_condenser(
    sub_data::Dict{String, Any},
    pm_data::Dict{String, Any},
    control_bus::Int,
)
    is_zero_pg = sub_data["pg"] == 0.0
    has_q_limits = (sub_data["qmax"] != 0.0 || sub_data["qmin"] != 0.0)
    has_zero_p_limits = (sub_data["pmax"] == 0.0 && sub_data["pmin"] == 0.0)
    zero_control_mode = sub_data["m_control_mode"] == 0
    is_pv_bus = pm_data["bus"][control_bus]["bus_type"] == PM_BUS_TYPE_PV

    if is_zero_pg && has_q_limits && has_zero_p_limits && zero_control_mode
        if !is_pv_bus
            @warn "Generator $(control_bus) is likely a synchronous condenser but not connected to a PV bus."
        end
        return true
    end
    return false
end

_is_disconnected_isolated_bus(pm_data::Dict{String, Any}, bus::Int) =
    pm_data["bus"][bus]["bus_type"] == PM_BUS_TYPE_ISOLATED &&
    !(bus in pm_data["connected_buses"])

# The RAW record of the device and the state of its switch disagree. The switch decides.
function _warn_disconnected_injector(
    pm_data::Dict{String, Any},
    bus::Int,
    device::String,
)
    ext = get(pm_data["bus"][bus], "ext", Dict{String, Any}())
    location = if haskey(ext, "nb_node")
        "node $(ext["nb_node"]) of substation $(ext["nb_substation"]), bus $(ext["nb_bus"])"
    else
        "bus $bus"
    end
    if bus in get(pm_data, "open_switch_buses", Set{Int}())
        @warn "$device at $location is AVAILABLE in its own record, but the SWITCH that connects it is OPEN. The switch decides: the parser sets the device to unavailable. PSS(R)E can count this device in the power balance of its bus."
    else
        @warn "$device at $location is AVAILABLE in its own record, but its bus is out of service and has no connection. The parser sets the device to unavailable."
    end
    return
end

function _determine_injector_status(
    sub_data::Dict{String, Any},
    pm_data::Dict{String, Any},
    gen_bus::Int,
    status_key::String,
    bus_conversion_list::String,
    device::String,
)
    # Special case for FACTS:  MODE = 0 -> Unavailable, MODE = 1 -> Normal mode, MODE = 2 -> Link bypassed
    if status_key == "MODE"
        device_status = pop!(sub_data, status_key) != 0
    else
        device_status = pop!(sub_data, status_key) == 1
    end
    # If device is off keep it off.
    if !device_status
        return false
    end
    # If device is on check the topology and status of the bus it is connected to.
    if pm_data["bus"][gen_bus]["bus_type"] == PM_BUS_TYPE_ISOLATED
        gen_bus_connected = gen_bus ∈ pm_data["connected_buses"]
        if gen_bus_connected && device_status
            @warn "Device connected to bus $(gen_bus) is marked as available, but the bus is set isolated and not topologically isolated. Setting device status to 1 and the bus added to candidate for conversion."
            push!(pm_data[bus_conversion_list], gen_bus)
            pm_data["bus"][gen_bus]["bus_status"] = true
            return true
        elseif !gen_bus_connected && device_status
            _warn_disconnected_injector(pm_data, gen_bus, device)
            pm_data["bus"][gen_bus]["bus_status"] = false
            return false
        else
            error("Unrecognized generator and bus status combination.")
        end
    else
        sub_data["gen_status"] = true
        return true
    end
end

"""
    _psse2pm_generator!(pm_data, pti_data)

Parses PSS(R)E-style Generator data in a PowerModels-style Dict. "source_id" is
given by `["I", "ID"]` in PSS(R)E Generator specification.
"""
function _psse2pm_generator!(pm_data::Dict, pti_data::Dict, import_all::Bool, nb)
    @info "Parsing PSS(R)E Generator data into a PowerModels Dict..."
    if haskey(pti_data, "GENERATOR")
        pm_data["gen"] = Vector{Dict{String, Any}}(undef, length(pti_data["GENERATOR"]))
        for (ix, gen) in enumerate(pti_data["GENERATOR"])
            sub_data = Dict{String, Any}()
            bus_number = pop!(gen, "I")
            gen_id = pop!(gen, "ID")
            sub_data["gen_bus"] = _nb_target(nb, bus_number, "M", nothing, gen_id)
            sub_data["gen_status"] =
                _determine_injector_status(
                    gen,
                    pm_data,
                    sub_data["gen_bus"],
                    "STAT",
                    "candidate_isolated_to_pv_buses",
                    "Generator $(_psse_id(gen_id))",
                )
            sub_data["pg"] = pop!(gen, "PG")
            sub_data["qg"] = pop!(gen, "QG")
            sub_data["vg"] = pop!(gen, "VS")
            sub_data["mbase"] = pop!(gen, "MBASE")
            sub_data["pmin"] = pop!(gen, "PB")
            sub_data["pmax"] = pop!(gen, "PT")
            sub_data["qmin"] = pop!(gen, "QB")
            sub_data["qmax"] = pop!(gen, "QT")
            sub_data["rt_source"] = pop!(gen, "RT")
            sub_data["xt_source"] = pop!(gen, "XT")
            sub_data["r_source"] = pop!(gen, "ZR")
            sub_data["x_source"] = pop!(gen, "ZX")
            sub_data["m_control_mode"] = pop!(gen, "WMOD")

            if _is_synch_condenser(sub_data, pm_data, bus_number)
                sub_data["fuel"] = "SYNC_COND"
                sub_data["type"] = "SYNC_COND"
            end

            sub_data["ext"] = Dict{String, Any}(
                "WPF" => pop!(gen, "WPF"),
                "WMOD" => sub_data["m_control_mode"],
                "GTAP" => pop!(gen, "GTAP"),
                "IREG" => pop!(gen, "IREG"),
                "RMPCT" => pop!(gen, "RMPCT"),
            )
            if pm_data["source_version"] == "35"
                sub_data["ext"]["NREG"] = pop!(gen, "NREG")
                sub_data["ext"]["BASLOD"] = pop!(gen, "BASLOD")
            elseif pm_data["source_version"] == "34"
                # v34 has NREG but not yet BASLOD
                sub_data["ext"]["NREG"] = pop!(gen, "NREG")
            elseif pm_data["source_version"] ∉ PSSE_LEGACY_RATING_VERSIONS
                error("Unsupported PSS(R)E source version: $(pm_data["source_version"])")
            end
            sub_data["regulated_bus_number"] = _nb_regulated_bus(
                nb,
                sub_data["ext"]["IREG"],
                get(sub_data["ext"], "NREG", 0),
                bus_number,
                sub_data["gen_bus"],
            )

            # Default Cost functions
            sub_data["model"] = 2
            sub_data["startup"] = 0.0
            sub_data["shutdown"] = 0.0
            sub_data["ncost"] = 2
            sub_data["cost"] = [1.0, 0.0]

            sub_data["source_id"] = ["generator", string(bus_number), gen_id]
            sub_data["index"] = ix

            if import_all
                _import_remaining_keys!(sub_data, gen)
            end

            pm_data["gen"][ix] = sub_data
        end
    else
        pm_data["gen"] = Vector{Dict{String, Any}}()
    end
end

function _psse2pm_area_interchange!(pm_data::Dict, pti_data::Dict, import_all::Bool)
    @info "Parsing PSS(R)E AreaInterchange data into a PowerModels Dict..."
    pm_data["area_interchange"] = []

    if haskey(pti_data, "AREA INTERCHANGE")
        for area_int in pti_data["AREA INTERCHANGE"]
            sub_data = Dict{String, Any}()
            sub_data["area_name"] = pop!(area_int, "ARNAME")
            sub_data["area_number"] = pop!(area_int, "I")
            sub_data["bus_number"] = pop!(area_int, "ISW")
            sub_data["net_interchange"] = pop!(area_int, "PDES")
            sub_data["tol_interchange"] = pop!(area_int, "PTOL")
            sub_data["source_id"] = ["area_interchange", sub_data["area_number"]]
            sub_data["index"] = length(pm_data["area_interchange"]) + 1
            if import_all
                _import_remaining_keys!(sub_data, area_int)
            end

            push!(pm_data["area_interchange"], sub_data)
        end
    end
end

"""
Flags each area's interchange-control bus (the AREA INTERCHANGE record's ISW field)
with `"area_slack" => true` on its bus record when it is a PV bus, so downstream
consumers can distinguish per-area slack buses from the system-wide REF bus. A REF
target is left alone; any other bus type or a missing bus warns and is skipped.

When node-breaker materialization has moved the ISW bus's voltage-control status to
one of its node-buses, the flag follows the status to that node-bus.
"""
function _psse2pm_area_slack!(pm_data::Dict)
    haskey(pm_data, "area_interchange") || return
    for area_data in pm_data["area_interchange"]
        isw = get(area_data, "bus_number", 0)
        iszero(isw) && continue
        area_number = string(get(area_data, "area_number", ""))
        if !haskey(pm_data["bus"], isw)
            @warn "Area $area_number interchange-control bus (ISW=$isw) was not found among parsed buses; skipping area-slack assignment."
            continue
        end
        isw_bus = pm_data["bus"][isw]
        bus_type = isw_bus["bus_type"]
        if !(bus_type in (PM_BUS_TYPE_PV, PM_BUS_TYPE_REF))
            moved_to = get(
                get(() -> Dict{String, Any}(), isw_bus, "ext"),
                "nb_bus_type_moved_to",
                nothing,
            )
            if moved_to !== nothing && haskey(pm_data["bus"], moved_to)
                isw_bus = pm_data["bus"][moved_to]
                bus_type = isw_bus["bus_type"]
            end
        end
        if bus_type == PM_BUS_TYPE_PV
            isw_bus["area_slack"] = true
        elseif bus_type == PM_BUS_TYPE_REF
            @debug "Area $area_number interchange-control bus (ISW=$isw) is the system REF bus"
        else
            @warn "Area $area_number interchange-control bus (ISW=$isw) has bus_type $bus_type; expected PV (2) or REF (3). Skipping area-slack assignment."
        end
    end
    return
end

function _psse2pm_interarea_transfer!(pm_data::Dict, pti_data::Dict, import_all::Bool)
    @info "Parsing PSS(R)E InterAreaTransfer data into a PowerModels Dict..."
    pm_data["interarea_transfer"] = []

    if haskey(pti_data, "INTER-AREA TRANSFER")
        for interarea in pti_data["INTER-AREA TRANSFER"]
            sub_data = Dict{String, Any}()
            sub_data["area_from"] = pop!(interarea, "ARFROM")
            sub_data["area_to"] = pop!(interarea, "ARTO")
            sub_data["transfer_id"] = pop!(interarea, "TRID")
            sub_data["power_transfer"] = pop!(interarea, "PTRAN")
            sub_data["source_id"] = [
                "interarea_transfer",
                sub_data["area_from"],
                sub_data["area_to"],
                sub_data["transfer_id"],
            ]
            sub_data["index"] = length(pm_data["interarea_transfer"]) + 1
            if import_all
                _import_remaining_keys!(sub_data, interarea)
            end

            push!(pm_data["interarea_transfer"], sub_data)
        end
    end
end

function _psse2pm_zone!(pm_data::Dict, pti_data::Dict, import_all::Bool)
    @info "Parsing PSS(R)E Zone data into a PowerModels Dict..."
    pm_data["zone"] = []

    if haskey(pti_data, "ZONE")
        for zone in pti_data["ZONE"]
            sub_data = Dict{String, Any}()
            sub_data["zone_number"] = pop!(zone, "I")
            sub_data["zone_name"] = pop!(zone, "ZONAME")
            sub_data["source_id"] = ["zone", sub_data["zone_number"]]
            sub_data["index"] = length(pm_data["zone"]) + 1
            if import_all
                _import_remaining_keys!(sub_data, zone)
            end

            push!(pm_data["zone"], sub_data)
        end
    end
end

function _psse2pm_owner!(pm_data::Dict, pti_data::Dict, import_all::Bool)
    @info "Parsing PSS(R)E Owner data into a PowerModels Dict..."
    pm_data["owner"] = []

    if haskey(pti_data, "OWNER")
        for owner in pti_data["OWNER"]
            sub_data = Dict{String, Any}()
            sub_data["owner_number"] = pop!(owner, "I")
            sub_data["owner_name"] = pop!(owner, "OWNAME")
            sub_data["source_id"] = ["owner", sub_data["owner_number"]]
            sub_data["index"] = length(pm_data["owner"]) + 1
            if import_all
                _import_remaining_keys!(sub_data, owner)
            end

            push!(pm_data["owner"], sub_data)
        end
    end
end

"""
    _psse2pm_bus!(pm_data, pti_data)

Parses PSS(R)E-style Bus data into a PowerModels-style Dict. "source_id" is given
by ["I", "NAME"] in PSS(R)E Bus specification.
"""
function _psse2pm_bus!(pm_data::Dict, pti_data::Dict, import_all::Bool)
    @info "Parsing PSS(R)E Bus data into a PowerModels Dict..."
    pm_data["has_isolated_type_buses"] = false
    pm_data["bus"] = Dict{Int, Any}()
    if haskey(pti_data, "BUS")
        for bus in pti_data["BUS"]
            sub_data = Dict{String, Any}()

            sub_data["bus_i"] = bus["I"]
            sub_data["bus_type"] = pop!(bus, "IDE")
            if sub_data["bus_type"] == PM_BUS_TYPE_ISOLATED
                if pm_data["has_isolated_type_buses"] == false # only warn the first time encountered
                    @warn "The PSS(R)E data contains buses designated as isolated. The parser will check if the buses are connected or topologically isolated."
                    pm_data["has_isolated_type_buses"] = true
                end
                sub_data["bus_status"] = false
                pm_data["connected_buses"] = Set{Int}()
                pm_data["candidate_isolated_to_pq_buses"] = Set{Int}()
                pm_data["candidate_isolated_to_pv_buses"] = Set{Int}()
            else
                sub_data["bus_status"] = true
            end
            sub_data["area"] = pop!(bus, "AREA")
            sub_data["vm"] = pop!(bus, "VM")
            sub_data["va"] = pop!(bus, "VA")
            sub_data["base_kv"] = pop!(bus, "BASKV")
            sub_data["zone"] = pop!(bus, "ZONE")
            sub_data["name"] = pop!(bus, "NAME")
            sub_data["vmax"] = pop!(bus, "NVHI")
            sub_data["vmin"] = pop!(bus, "NVLO")
            sub_data["hidden"] = false

            sub_data["source_id"] = ["bus", "$(bus["I"])"]
            sub_data["index"] = pop!(bus, "I")

            gl = pop!(bus, "GL", 0.0)
            bl = pop!(bus, "BL", 0.0)
            if gl != 0.0 || bl != 0.0
                if !haskey(pm_data, "shunt")
                    pm_data["shunt"] = []
                end
                shunt_data = Dict{String, Any}()
                shunt_data["shunt_bus"] = sub_data["bus_i"]
                shunt_data["gs"] = gl
                shunt_data["bs"] = bl
                shunt_data["status"] = sub_data["bus_status"]
                shunt_data["source_id"] = ["bus", "$(sub_data["bus_i"])"]
                shunt_data["index"] = length(pm_data["shunt"]) + 1
                push!(pm_data["shunt"], shunt_data)
            end

            if import_all
                _import_remaining_keys!(sub_data, bus)
            end

            if haskey(pm_data["bus"], sub_data["bus_i"])
                error("Repeated $(sub_data["bus_i"])")
            end
            pm_data["bus"][sub_data["bus_i"]] = sub_data
        end
    end
    return
end

# A blank (or absent) numeric field reaches this layer as an empty string, the PTI
# element parser's "unspecified" marker; PSS/E semantics for an unspecified DGEN field
# are 0.0/off.
_dgen_field_value(x::Number) = Float64(x)
_dgen_field_value(::AbstractString) = 0.0

"""
    _psse2pm_load!(pm_data, pti_data)

Parses PSS(R)E-style Load data into a PowerModels-style Dict. "source_id" is given
by `["I", "ID"]` in the PSS(R)E Load specification.
"""
function _psse2pm_load!(pm_data::Dict, pti_data::Dict, import_all::Bool, nb)
    @info "Parsing PSS(R)E Load data into a PowerModels Dict..."
    pm_data["load"] = []
    pm_data["distributed_generation"] = []
    if haskey(pti_data, "LOAD")
        for load in pti_data["LOAD"]
            sub_data = Dict{String, Any}()
            bus_number = pop!(load, "I")
            load_id = pop!(load, "ID")
            sub_data["load_bus"] = _nb_target(nb, bus_number, "L", nothing, load_id)
            dgenp = _dgen_field_value(pop!(load, "DGENP", 0.0))
            dgenq = _dgen_field_value(pop!(load, "DGENQ", 0.0))
            dgenm = _dgen_field_value(pop!(load, "DGENM", 0.0))
            sub_data["area"] = pop!(load, "AREA")
            sub_data["pd"] = pop!(load, "PL")
            sub_data["qd"] = pop!(load, "QL")
            sub_data["pi"] = pop!(load, "IP")
            sub_data["qi"] = pop!(load, "IQ")
            sub_data["py"] = pop!(load, "YP")
            # Reactive power component of constant Y load.
            # Positive for an inductive load (consumes Q)
            # Negative for a capacitive load (injects Q)
            sub_data["qy"] = -pop!(load, "YQ")
            sub_data["conformity"] = pop!(load, "SCALE")
            sub_data["source_id"] = ["load", bus_number, load_id]
            sub_data["interruptible"] = pop!(load, "INTRPT")
            sub_data["ext"] = Dict{String, Any}()

            if pm_data["source_version"] == "35"
                sub_data["ext"]["LOADTYPE"] = pop!(load, "LOADTYPE", "")
            elseif pm_data["source_version"] == "34" ||
                   pm_data["source_version"] ∈ PSSE_LEGACY_RATING_VERSIONS
                # LOADTYPE first appears in v35
                sub_data["ext"]["LOADTYPE"] = ""
            else
                error("Unsupported PSS(R)E source version: $(pm_data["source_version"])")
            end

            sub_data["status"] =
                _determine_injector_status(
                    load,
                    pm_data,
                    sub_data["load_bus"],
                    "STATUS",
                    "candidate_isolated_to_pq_buses",
                    "Load $(_psse_id(load_id))",
                )
            sub_data["index"] = length(pm_data["load"]) + 1
            if import_all
                _import_remaining_keys!(sub_data, load)
            end

            if dgenp != 0.0 || dgenq != 0.0
                load_bus = sub_data["load_bus"]
                dgen_status =
                    !iszero(dgenm) &&
                    !_is_disconnected_isolated_bus(pm_data, load_bus)
                if !iszero(dgenm) && !dgen_status
                    _warn_disconnected_injector(
                        pm_data,
                        load_bus,
                        "Distributed generation of load $(_psse_id(load_id))",
                    )
                end
                dgen_data = Dict{String, Any}(
                    # Co-located with its parent load, so it follows the load onto the
                    # node-bus the LOAD terminal selected.
                    "bus" => sub_data["load_bus"],
                    "pg" => dgenp,
                    "qg" => dgenq,
                    "status" => Int(dgen_status),
                    "source_id" => [
                        "distributed_generation",
                        bus_number,
                        String(strip(load_id)),
                    ],
                    "index" => length(pm_data["distributed_generation"]) + 1,
                )
                push!(pm_data["distributed_generation"], dgen_data)
            end
            push!(pm_data["load"], sub_data)
        end
    end
end

"""
The admittance blocks a SWITCHED SHUNT record defines, in the order they switch on.

PSS(R)E describes block `i` by a step count `Ni` and a per-step admittance `Bi` (plus, in
v35, a status `Si`), and reads them as a contiguous run starting at block 1.
"""
function _switched_shunt_blocks(switched_shunt::Dict)
    step_number = Int[]
    y_increment = Float64[]
    for i in 1:8
        steps = get(switched_shunt, "N$i", 0)
        increment = get(switched_shunt, "B$i", 0.0)
        # Edge case: per the POM, a zero value for `Ni` or `Bi` terminates the list early. 
        (steps == 0 || increment == 0.0) && break
        push!(step_number, steps)
        push!(y_increment, increment)
    end
    return step_number, y_increment
end

# PSS(R)E MODSW codes that adjust the shunt in discrete steps: 1 (local voltage) and the
# remote-quantity modes 3/4/5. Mode 0 is locked and mode 2 is continuous; both are handled
# separately in `_binit_is_authoritative`.
const _DISCRETE_SWITCHED_SHUNT_MODES = (1, 3, 4, 5)

"""
Whether a SWITCHED SHUNT record's `BINIT` should be used as the device's admittance. Per the
POM, this is the case when one of the following is met:

  * the shunt is locked (`MODSW == 0`), or sits on a type 3 (swing) bus;
  * the shunt is continuously controlled (`MODSW == 2`);
  * the record carries no per-block status (versions before v35);
  * the caller declares the case solved.

Otherwise, BINIT is only a starting value, and device admittance is calculated
from the engaged blocks.
"""
function _binit_is_authoritative(
    control_mode::Int,
    bus_type::Int,
    has_block_status::Bool,
    solved_case::Bool,
)
    solved_case && return true
    has_block_status || return true
    bus_type == PM_BUS_TYPE_REF && return true
    return !(control_mode in _DISCRETE_SWITCHED_SHUNT_MODES)
end

"""
    _psse2pm_shunt!(pm_data, pti_data)

Parses PSS(R)E-style Fixed and Switched Shunt data into a PowerModels-style
Dict. "source_id" is given by `["I", "ID"]` for Fixed Shunts, and `["I", "SWREM"]`
for Switched Shunts, as given by the PSS(R)E Fixed and Switched Shunts
specifications. `solved_case` declares the RAW to have been written out from a converged
power flow, which decides whether each switched shunt keeps its BINIT — see
`_binit_is_authoritative`.
"""
function _psse2pm_shunt!(
    pm_data::Dict,
    pti_data::Dict,
    import_all::Bool,
    nb,
    solved_case::Bool,
)
    @info "Parsing PSS(R)E Fixed & Switched Shunt data into a PowerModels Dict..."

    # bus records may have already contributed shunt entries
    if !haskey(pm_data, "shunt")
        pm_data["shunt"] = []
    end
    if haskey(pti_data, "FIXED SHUNT")
        for shunt in pti_data["FIXED SHUNT"]
            sub_data = Dict{String, Any}()

            bus_number = pop!(shunt, "I")
            shunt_id = pop!(shunt, "ID")
            sub_data["shunt_bus"] = _nb_target(nb, bus_number, "F", nothing, shunt_id)
            sub_data["gs"] = pop!(shunt, "GL")
            sub_data["bs"] = pop!(shunt, "BL")
            sub_data["status"] = _determine_injector_status(
                shunt,
                pm_data,
                sub_data["shunt_bus"],
                "STATUS",
                "candidate_isolated_to_pq_buses",
                "Fixed shunt $(_psse_id(shunt_id))",
            )

            sub_data["source_id"] = ["fixed shunt", bus_number, shunt_id]
            sub_data["index"] = length(pm_data["shunt"]) + 1

            if import_all
                _import_remaining_keys!(sub_data, shunt)
            end
            push!(pm_data["shunt"], sub_data)
        end
    end

    pm_data["switched_shunt"] = []
    if haskey(pti_data, "SWITCHED SHUNT")
        for switched_shunt in pti_data["SWITCHED SHUNT"]
            sub_data = Dict{String, Any}()

            bus_number = pop!(switched_shunt, "I")
            # v35 gives each switched shunt an ID column; earlier versions allow only
            # one per bus, which the PSS(R)E TERMINAL data identifies as "1".
            if pm_data["source_version"] == "35"
                sub_data["sw_id"] = pop!(switched_shunt, "ID")
            end
            sub_data["shunt_bus"] = _nb_target(
                nb,
                bus_number,
                "S",
                nothing,
                get(sub_data, "sw_id", "1"),
            )
            sub_data["gs"] = 0.0
            # The device's solved admittance goes to its own `solved_admittance` key
            # so downstream can tell "solved total" from "total based on engaged blocks,"
            # which differ in continuous mode.
            sub_data["bs"] = 0.0
            binit = pop!(switched_shunt, "BINIT")
            sub_data["status"] = _determine_injector_status(
                switched_shunt,
                pm_data,
                sub_data["shunt_bus"],
                "STAT",
                "candidate_isolated_to_pq_buses",
                "Switched shunt $(_psse_id(get(sub_data, "sw_id", "1")))",
            )
            sub_data["admittance_limits"] =
                (pop!(switched_shunt, "VSWLO"), pop!(switched_shunt, "VSWHI"))

            # N1..N8 hold the step count of each admittance block, B1..B8 its admittance.
            step_number, y_increment = _switched_shunt_blocks(switched_shunt)
            sub_data["step_number"] = step_number
            # `y_increment` is an admittance: the record's Bi is a susceptance.
            sub_data["y_increment"] = complex.(0.0, y_increment)

            sub_data["control_mode"] = switched_shunt["MODSW"]
            # pti.jl names the regulated-bus column "SWREM" for every source version,
            # including v35 where the PSS/E spec itself calls it SWREG.
            nreg = if pm_data["source_version"] ∈ PSSE_TWELVE_RATING_VERSIONS
                switched_shunt["NREG"]
            else
                0
            end
            sub_data["regulated_bus_number"] = _nb_regulated_bus(
                nb,
                switched_shunt["SWREM"],
                nreg,
                bus_number,
                sub_data["shunt_bus"],
            )

            sub_data["ext"] = Dict{String, Any}(
                "ADJM" => switched_shunt["ADJM"],
                "RMPCT" => switched_shunt["RMPCT"],
                "RMIDNT" => switched_shunt["RMIDNT"],
            )

            has_block_status = pm_data["source_version"] == "35"
            if has_block_status
                # Si are block statuses, not step counts, so 1 => all steps on.
                sub_data["number_engaged"] = [
                    get(switched_shunt, "S$i", 1) != 0 ? steps : 0 for
                    (i, steps) in enumerate(step_number)
                ]
            elseif pm_data["source_version"] == "34" ||
                   pm_data["source_version"] ∈ PSSE_LEGACY_RATING_VERSIONS
                # Pre-v35 SWITCHED SHUNT records carry no per-block status, so initialize to
                # all-off and take admittance from BINIT.
                sub_data["number_engaged"] = zeros(Int, length(step_number))
            else
                error("Unsupported PSS(R)E source version: $(pm_data["source_version"])")
            end
            if pm_data["source_version"] ∈ PSSE_TWELVE_RATING_VERSIONS
                sub_data["ext"]["NREG"] = pop!(switched_shunt, "NREG")
            end

            # only keep BINIT where it states the device's actual admittance. The swing-bus
            # rule is about the RAW's own bus I, so it reads `bus_number`: a node-breaker
            # `shunt_bus` can be a node-bus still initialized to PQ at this point.
            if _binit_is_authoritative(
                Int(sub_data["control_mode"]),
                pm_data["bus"][bus_number]["bus_type"],
                has_block_status,
                solved_case,
            )
                sub_data["solved_admittance"] = binit
            end

            sub_data["index"] = length(pm_data["switched_shunt"]) + 1
            sub_data["source_id"] = ["switched shunt", bus_number, sub_data["index"]]

            if import_all
                _import_remaining_keys!(sub_data, switched_shunt)
            end
            push!(pm_data["switched_shunt"], sub_data)
        end
    end
end

function apply_tap_correction!(
    windv_value::Float64,
    transformer::Dict{String, Any},
    cod_key::String,
    rmi_key::String,
    rma_key::String,
    ntp_key::String,
    cw_value::Int64,
    winding_name::String,
)
    # Only |COD| 1/2 define a tap ladder; 3/4/5 are phase-shift, DC-line and asymmetric
    # control, whose RMI/RMA bracket an angle or a flow rather than a turns ratio.
    if abs(transformer[cod_key]) ∈ (1, 2) && cw_value ∈ (1, 2, 3)
        tap_positions = collect(
            range(
                transformer[rmi_key],
                transformer[rma_key];
                length = Int(transformer[ntp_key]),
            ),
        )
        closest_tap_ix = argmin(abs.(tap_positions .- windv_value))
        if !isapprox(
            windv_value,
            tap_positions[closest_tap_ix];
            atol = PARSER_TAP_RATIO_CORRECTION_TOL,
        )
            @warn "Transformer $winding_name winding tap setting is not on a step; $windv_value set to $(tap_positions[closest_tap_ix])"
            return tap_positions[closest_tap_ix]
        end
    end
    return windv_value
end

"""
Return winding `winding`'s `(RMI, RMA)` in the units of its modeled turns ratio, where
`turns_ratio_scale` maps the record's CW-unit WINDV onto that ratio. Phase-shift objectives
(|COD| 3 or 5) bracket an angle in degrees instead, which CW does not touch.
"""
function _tap_ratio_limits(
    transformer::Dict{String, Any},
    winding::Int,
    turns_ratio_scale::Float64,
)
    rmi, rma = transformer["RMI$winding"], transformer["RMA$winding"]
    if abs(transformer["COD$winding"]) ∈ (3, 5)
        return rmi, rma
    end
    return rmi * turns_ratio_scale, rma * turns_ratio_scale
end

# Two-winding records name their buses "f_bus"/"t_bus", three-winding ones
# "bus_primary"/"bus_secondary"/"bus_tertiary"; both reach the warning below.
"""`I-J` for a two-winding identity (K = 0), `I-J-K` for a three-winding one."""
function _transformer_identity_label(identity::Tuple)
    i, j, k = identity[1], identity[2], identity[3]
    if k == 0
        return "$i-$j"
    end
    return "$i-$j-$k"
end

function _transformer_bus_label(sub_data::Dict)
    haskey(sub_data, "f_bus") && return "$(sub_data["f_bus"]) -> $(sub_data["t_bus"])"
    return string(
        sub_data["bus_primary"], " -> ", sub_data["bus_secondary"],
        " -> ", sub_data["bus_tertiary"],
    )
end

# Base Power has a different key in sub_data depending on the number of windings.
# CM=2 gives MAG1/MAG2 on SBASE1-2 and winding-one nominal voltage NOMV1; the series
# impedance is on winding-one bus base voltage, so rebase the admittance by
# (V_bus/NOMV1)^2. No correction if NOMV1 = 0 (it is then the bus base voltage) or
# BASKV = 0 (PSS/E's default: there is no bus base to rebase onto).
function _transformer_mag_pu_conversion(
    transformer::Dict,
    sub_data::Dict,
    base_power::Float64,
    bus_kv::Float64,
)
    nomv1 = transformer["NOMV1"]
    voltage_factor = (iszero(nomv1) || iszero(bus_kv)) ? 1.0 : (bus_kv / nomv1)^2
    if isapprox(transformer["MAG1"], 0.0; atol = ZERO_IMPEDANCE_REACTANCE_THRESHOLD) &&
       isapprox(transformer["MAG2"], 0.0; atol = ZERO_IMPEDANCE_REACTANCE_THRESHOLD)
        @warn "Transformer $(_transformer_bus_label(sub_data)) has zero MAG1 and MAG2 values."
        return 0.0, 0.0
    else
        G_pu = PSSE_MICRO_UNIT_SCALE * transformer["MAG1"] / base_power
        mag_diff = transformer["MAG2"]^2 - G_pu^2
        @assert mag_diff >= -ZERO_IMPEDANCE_REACTANCE_THRESHOLD
        # The magnetizing branch is inductive: MAG2 under CM=2 is the exciting current
        # magnitude (positive by convention), so the susceptance it implies is the
        # negative root, matching the already-negative MAG2 a CM=1 record supplies.
        B_pu = -sqrt(max(0.0, mag_diff))
        return G_pu * voltage_factor, B_pu * voltage_factor
    end
end

"""
    _psse2pm_transformer!(pm_data, pti_data)

Parses PSS(R)E-style Transformer data into a PowerModels-style Dict. "source_id"
is given by `["I", "J", "K", "CKT", "winding"]`, where "winding" is 0 if
transformer is two-winding, and 1, 2, or 3 for three-winding, and the remaining
keys are defined in the PSS(R)E Transformer specification.
"""
function _psse2pm_transformer!(pm_data::Dict, pti_data::Dict, import_all::Bool, nb)
    @info "Parsing PSS(R)E Transformer data into a PowerModels Dict..."
    if !haskey(pm_data, "branch")
        pm_data["branch"] = []
    end

    if haskey(pti_data, "TRANSFORMER")
        starbus_id = 10^ceil(Int, log10(abs(_find_max_bus_id(pm_data)))) + 1
        # PSS/E identifies a transformer by its RAW bus numbers and circuit id; the id is
        # compared stripped and case-folded, as PSS/E does. Only the record read first
        # under an identity is kept.
        seen_transformers = Set{Tuple{Int, Int, Int, String}}()
        for transformer in pti_data["TRANSFORMER"]
            identity = (
                transformer["I"],
                transformer["J"],
                transformer["K"],
                _psse_id(transformer["CKT"]),
            )
            if identity in seen_transformers
                @warn "Duplicate TRANSFORMER record between buses $(_transformer_identity_label(identity)) with circuit id '$(identity[4])'; keeping the record read first and dropping this one."
                continue
            end
            push!(seen_transformers, identity)

            if !(transformer["CZ"] in (1, 2, 3))
                @warn(
                    "transformer CZ value outside of valid bounds assuming the default value of 1.  Given $(transformer["CZ"]), should be 1, 2 or 3",
                )
                transformer["CZ"] = 1
            end

            if !(transformer["CW"] in (1, 2, 3))
                @warn(
                    "transformer CW value outside of valid bounds assuming the default value of 1.  Given $(transformer["CW"]), should be 1, 2 or 3",
                )
                transformer["CW"] = 1
            end

            if !(transformer["CM"] in (1, 2))
                @warn(
                    "transformer CM value outside of valid bounds assuming the default value of 1.  Given $(transformer["CM"]), should be 1 or 2",
                )
                transformer["CM"] = 1
            end

            # A turns ratio in kV or on NOMV is defined against the winding bus base.
            if transformer["CW"] != 1
                for bus in (transformer["I"], transformer["J"], transformer["K"])
                    if bus != 0 && iszero(_get_bus_value(bus, "base_kv", pm_data))
                        throw(
                            IS.DataFormatError(
                                "Transformer $(_transformer_identity_label(identity)) " *
                                "circuit '$(identity[4])' has CW=$(transformer["CW"]) " *
                                "but bus $bus has BASKV=0, so its turns ratio is undefined.",
                            ),
                        )
                    end
                end
            end

            if transformer["K"] == 0  # Two-winding Transformers
                sub_data = Dict{String, Any}()

                sub_data["f_bus"] =
                    _nb_target(
                        nb,
                        transformer["I"],
                        _TRANSFORMER_2W_TERMINAL_TYPES,
                        transformer["J"],
                        transformer["CKT"],
                    )
                sub_data["t_bus"] =
                    _nb_target(
                        nb,
                        transformer["J"],
                        _TRANSFORMER_2W_TERMINAL_TYPES,
                        transformer["I"],
                        transformer["CKT"],
                    )
                if pm_data["has_isolated_type_buses"]
                    bus_from = pm_data["bus"][sub_data["f_bus"]]
                    bus_to = pm_data["bus"][sub_data["t_bus"]]
                    if !(
                        bus_from["bus_type"] == PM_BUS_TYPE_ISOLATED ||
                        bus_to["bus_type"] == PM_BUS_TYPE_ISOLATED
                    )
                        push!(pm_data["connected_buses"], sub_data["f_bus"])
                        push!(pm_data["connected_buses"], sub_data["t_bus"])
                    end
                end

                # Store base_power
                if transformer["SBASE1-2"] < 0.0
                    throw(
                        IS.InvalidValue(
                            "Transformer $(sub_data["f_bus"]) -> $(sub_data["t_bus"]) has non-positive base power SBASE1-2: $(transformer["SBASE1-2"])",
                        ),
                    )
                end
                if iszero(transformer["SBASE1-2"])
                    sub_data["base_power"] = pm_data["baseMVA"]
                else
                    sub_data["base_power"] = transformer["SBASE1-2"]
                end
                # Impedance and admittance are converted onto the winding bus base
                # voltages (PSS/E uses NOMV only for CM=2 magnetizing data and the CW=3
                # tap), so those are the declared bases; NOMV1/NOMV2 stay in "ext".
                sub_data["base_voltage_from"] =
                    _get_bus_value(transformer["I"], "base_kv", pm_data)
                sub_data["base_voltage_to"] =
                    _get_bus_value(transformer["J"], "base_kv", pm_data)

                # Unit Transformations
                # Data must be stored in the DEVICE_BASE. The voltage base is the winding
                # bus's on both sides, so system pu -> device pu is the power ratio alone:
                # Z_pu_device = Z_pu_sys * S_device / S_sys
                mva_ratio = sub_data["base_power"] / pm_data["baseMVA"]
                if transformer["CZ"] == 2  # "for resistance and reactance in pu on system MVA base and winding voltage base"
                    # Compute br_r and br_x in pu of device base
                    br_r, br_x = transformer["R1-2"], transformer["X1-2"]
                else  # NOT "for resistance and reactance in pu on system MVA base and winding voltage base"
                    if transformer["CZ"] == 3  # "for transformer load loss in watts and impedance magnitude in pu on a specified MVA base and winding voltage base."
                        br_r =
                            PSSE_MICRO_UNIT_SCALE * transformer["R1-2"] /
                            sub_data["base_power"] # device pu
                        br_x = sqrt(transformer["X1-2"]^2 - br_r^2) # device pu
                    else # "CZ" = 1 in system base pu
                        @assert transformer["CZ"] == 1
                        br_r = transformer["R1-2"] * mva_ratio
                        br_x = transformer["X1-2"] * mva_ratio
                    end
                end

                # Zeq scaling for tap2 (see eq (4.21b) in PROGRAM APPLICATION GUIDE 1 in PSSE installation folder)
                # Unit Transformations
                if transformer["CW"] == 1  # "for off-nominal turns ratio in pu of winding bus base voltage"
                    br_r *= transformer["WINDV2"]^2
                    br_x *= transformer["WINDV2"]^2
                    # NOT "for off-nominal turns ratio in pu of winding bus base voltage"
                elseif transformer["CW"] == 2 # "for winding voltage in kV"
                    br_r *=
                        (
                            transformer["WINDV2"] /
                            _get_bus_value(transformer["J"], "base_kv", pm_data)
                        )^2
                    br_x *=
                        (
                            transformer["WINDV2"] /
                            _get_bus_value(transformer["J"], "base_kv", pm_data)
                        )^2
                elseif transformer["CW"] == 3  # "for off-nominal turns ratio in pu of nominal winding voltage, NOMV1, NOMV2 and NOMV3."
                    #The nominal (rated) Winding 2 voltage base in kV, or zero to indicate
                    # that nominal Winding 2 voltage is assumed to be identical to the base
                    # voltage of bus J. NOMV2 is used in converting tap ratio data between values
                    # in per unit of nominal Winding 2 voltage and values in per unit of Winding 2
                    #bus base voltage when CW is 3. NOMV2 = 0.0 by default.
                    if iszero(transformer["NOMV2"])
                        nominal_voltage_ratio = 1.0
                    else
                        nominal_voltage_ratio =
                            transformer["NOMV2"] /
                            _get_bus_value(transformer["J"], "base_kv", pm_data)
                    end

                    br_r *= (transformer["WINDV2"] * (nominal_voltage_ratio))^2
                    br_x *= (transformer["WINDV2"] * (nominal_voltage_ratio))^2
                else
                    error("invalid transformer $(transformer["CW"])")
                end

                if transformer["X1-2"] < 0.0 && br_x < 0.0
                    @warn "Transformer $(sub_data["f_bus"]) -> $(sub_data["t_bus"]) has negative impedance values X1-2: $(transformer["X1-2"]), br_x: $(br_x)"
                end

                sub_data["br_r"] = br_r
                sub_data["br_x"] = br_x

                if transformer["CM"] == 1
                    # Transform admittance to device per unit
                    mva_ratio_12 = sub_data["base_power"] / pm_data["baseMVA"]
                    sub_data["g_fr"] = transformer["MAG1"] / mva_ratio_12
                    sub_data["b_fr"] = transformer["MAG2"] / mva_ratio_12
                else # CM=2: MAG1 are no load loss in Watts and MAG2 is the exciting current in pu, in device base.
                    @assert transformer["CM"] == 2
                    G_pu, B_pu = _transformer_mag_pu_conversion(
                        transformer,
                        sub_data,
                        sub_data["base_power"],
                        _get_bus_value(transformer["I"], "base_kv", pm_data),
                    )
                    sub_data["g_fr"] = G_pu
                    sub_data["b_fr"] = B_pu
                end
                sub_data["g_to"] = 0.0
                sub_data["b_to"] = 0.0

                sub_data["ext"] = Dict{String, Any}(
                    "psse_name" => transformer["NAME"],
                    "CW" => transformer["CW"],
                    "CZ" => transformer["CZ"],
                    "CM" => transformer["CM"],
                    "COD1" => transformer["COD1"],
                    "CONT1" => transformer["CONT1"],
                    "NOMV1" => transformer["NOMV1"],
                    "NOMV2" => transformer["NOMV2"],
                    "WINDV1" => transformer["WINDV1"],
                    "WINDV2" => transformer["WINDV2"],
                    "SBASE1-2" => transformer["SBASE1-2"],
                    "RMI1" => transformer["RMI1"],
                    "RMA1" => transformer["RMA1"],
                    "NTP1" => transformer["NTP1"],
                    "R1-2" => transformer["R1-2"],
                    "X1-2" => transformer["X1-2"],
                    "MAG1" => transformer["MAG1"],
                    "MAG2" => transformer["MAG2"],
                )
                _import_transformer_psse_metadata!(sub_data["ext"], transformer)
                nmetr = transformer["NMETR"]
                if nmetr == 1
                    sub_data["ext"]["metered_end"] = "to"
                elseif nmetr == 2
                    sub_data["ext"]["metered_end"] = "from"
                else
                    throw(
                        DataFormatError(
                            "Transformer $(_transformer_identity_label(identity)) circuit '$(identity[4])' has NMETR=$nmetr; expected 1 or 2",
                        ),
                    )
                end

                if pm_data["source_version"] ∈ PSSE_LEGACY_RATING_VERSIONS
                    sub_data["rate_a"] = pop!(transformer, "RATA1")
                    sub_data["rate_b"] = pop!(transformer, "RATB1")
                    sub_data["rate_c"] = pop!(transformer, "RATC1")
                elseif pm_data["source_version"] ∈ PSSE_TWELVE_RATING_VERSIONS
                    sub_data["rate_a"] = pop!(transformer, "RATE11")
                    sub_data["rate_b"] = pop!(transformer, "RATE12")
                    sub_data["rate_c"] = pop!(transformer, "RATE13")

                    for i in 4:12
                        rate_key = "RATE1$i"
                        if haskey(transformer, rate_key)
                            sub_data["ext"][rate_key] = pop!(transformer, rate_key)
                        end
                    end
                else
                    error(
                        "Unsupported PSS(R)E source version: $(pm_data["source_version"])",
                    )
                end

                if sub_data["rate_a"] == 0.0
                    delete!(sub_data, "rate_a")
                end
                if sub_data["rate_b"] == 0.0
                    delete!(sub_data, "rate_b")
                end
                if sub_data["rate_c"] == 0.0
                    delete!(sub_data, "rate_c")
                end

                if import_all
                    sub_data["windv1"] = transformer["WINDV1"]
                    sub_data["windv2"] = transformer["WINDV2"]
                    sub_data["nomv1"] = transformer["NOMV1"]
                    sub_data["nomv2"] = transformer["NOMV2"]
                end

                windv1 = pop!(transformer, "WINDV1")
                windv1 = apply_tap_correction!(
                    windv1,
                    transformer,
                    "COD1",
                    "RMI1",
                    "RMA1",
                    "NTP1",
                    transformer["CW"],
                    "primary",
                )
                # Maps a winding 1 turns ratio in CW units onto the modeled tap, so the
                # RMA1/RMI1 that bracket WINDV1 bracket `tap` in the same units.
                tap_scale = 1.0 / pop!(transformer, "WINDV2")
                sub_data["shift"] = pop!(transformer, "ANG1")

                if transformer["CW"] != 1  # NOT "for off-nominal turns ratio in pu of winding bus base voltage"
                    tap_scale *=
                        _get_bus_value(transformer["J"], "base_kv", pm_data) /
                        _get_bus_value(transformer["I"], "base_kv", pm_data)
                    if transformer["CW"] == 3  # "for off-nominal turns ratio in pu of nominal winding voltage, NOMV1, NOMV2 and NOMV3."
                        if iszero(transformer["NOMV1"])
                            winding1_nominal_voltage =
                                _get_bus_value(transformer["I"], "base_kv", pm_data)
                        else
                            winding1_nominal_voltage = transformer["NOMV1"]
                        end

                        if iszero(transformer["NOMV2"])
                            winding2_nominal_voltage =
                                _get_bus_value(transformer["J"], "base_kv", pm_data)
                        else
                            winding2_nominal_voltage = transformer["NOMV2"]
                        end

                        tap_scale *= winding1_nominal_voltage / winding2_nominal_voltage
                    end
                end
                sub_data["tap"] = windv1 * tap_scale

                if import_all
                    sub_data["cw"] = transformer["CW"]
                end

                if transformer["STAT"] == 0 || transformer["STAT"] == 2
                    sub_data["br_status"] = 0
                else
                    sub_data["br_status"] = 1
                end

                sub_data["angmin"] = 0.0
                sub_data["angmax"] = 0.0

                sub_data["source_id"] = [
                    "transformer",
                    pop!(transformer, "I"),
                    pop!(transformer, "J"),
                    pop!(transformer, "K"),
                    String(strip(pop!(transformer, "CKT"))),
                    0,
                ]

                sub_data["transformer"] = true
                sub_data["correction_table"] = transformer["TAB1"]

                sub_data["index"] = length(pm_data["branch"]) + 1
                sub_data["COD1"] = transformer["COD1"]
                sub_data["CONT1"] = transformer["CONT1"]
                sub_data["RMI1"], sub_data["RMA1"] =
                    _tap_ratio_limits(transformer, 1, tap_scale)
                sub_data["VMA1"] = transformer["VMA1"]
                sub_data["VMI1"] = transformer["VMI1"]
                sub_data["RM_PRESENT1"] = transformer["RM_PRESENT1"]
                sub_data["VM_PRESENT1"] = transformer["VM_PRESENT1"]
                sub_data["NTP1"] = transformer["NTP1"]
                if import_all
                    _import_remaining_keys!(
                        sub_data,
                        transformer;
                        exclude = [
                            "I",
                            "J",
                            "K",
                            "CZ",
                            "CW",
                            "R1-2",
                            "R2-3",
                            "R3-1",
                            "X1-2",
                            "X2-3",
                            "X3-1",
                            "SBASE1-2",
                            "SBASE2-3",
                            "SBASE3-1",
                            "MAG1",
                            "MAG2",
                            "STAT",
                            "NOMV1",
                            "NOMV2",
                        ],
                    )
                end
                branch_isolated_bus_modifications!(pm_data, sub_data)
                push!(pm_data["branch"], sub_data)
            else  # Three-winding Transformers
                # Create 3w-transformer key
                if !haskey(pm_data, "3w_transformer")
                    pm_data["3w_transformer"] = []
                end

                raw_id1, raw_id2, raw_id3 =
                    transformer["I"], transformer["J"], transformer["K"]
                ckt3 = transformer["CKT"]
                bus_id1 = _nb_target_3w(nb, raw_id1, ckt3, (raw_id2, raw_id3))
                bus_id2 = _nb_target_3w(nb, raw_id2, ckt3, (raw_id1, raw_id3))
                bus_id3 = _nb_target_3w(nb, raw_id3, ckt3, (raw_id1, raw_id2))
                # Creates a starbus (or "dummy" bus) to which each winding of the transformer will connect
                starbus = _create_starbus_from_transformer(pm_data, transformer, starbus_id)
                pm_data["bus"][starbus_id] = starbus
                if pm_data["has_isolated_type_buses"]
                    bus_primary = pm_data["bus"][bus_id1]
                    bus_secondary = pm_data["bus"][bus_id2]
                    bus_tertiary = pm_data["bus"][bus_id3]
                    push!(pm_data["connected_buses"], starbus_id)   # Starbus should never be converted to isolated
                    # If one bus winding is isolated, the other two buses should still be considered connected:
                    !(bus_primary["bus_type"] == PM_BUS_TYPE_ISOLATED) &&
                        push!(pm_data["connected_buses"], bus_id1)
                    !(bus_secondary["bus_type"] == PM_BUS_TYPE_ISOLATED) &&
                        push!(pm_data["connected_buses"], bus_id2)
                    !(bus_tertiary["bus_type"] == PM_BUS_TYPE_ISOLATED) &&
                        push!(pm_data["connected_buses"], bus_id3)
                end
                # Add parameters to the 3w-transformer key
                sub_data = Dict{String, Any}()
                bases = [
                    transformer["SBASE1-2"],
                    transformer["SBASE2-3"],
                    transformer["SBASE3-1"],
                ]
                base_names = [
                    "base_power_12",
                    "base_power_23",
                    "base_power_31",
                ]

                for (ix, base) in enumerate(bases)
                    if base < 0.0
                        throw(
                            IS.InvalidValue(
                                "Transformer $(transformer["I"]) -> $(transformer["J"]) -> $(transformer["K"]) has negative base power $base",
                            ),
                        )
                    end
                    if iszero(base)
                        sub_data[base_names[ix]] = pm_data["baseMVA"]
                    else
                        sub_data[base_names[ix]] = base
                    end
                end

                # Bus base voltages, as for 2W; NOMV1-3 stay in "ext".
                sub_data["base_voltage_primary"] =
                    _get_bus_value(transformer["I"], "base_kv", pm_data)
                sub_data["base_voltage_secondary"] =
                    _get_bus_value(transformer["J"], "base_kv", pm_data)
                sub_data["base_voltage_tertiary"] =
                    _get_bus_value(transformer["K"], "base_kv", pm_data)

                mva_ratio_12 = sub_data["base_power_12"] / pm_data["baseMVA"]
                mva_ratio_23 = sub_data["base_power_23"] / pm_data["baseMVA"]
                mva_ratio_31 = sub_data["base_power_31"] / pm_data["baseMVA"]
                # Create 3 branches from a three winding transformer (one for each winding, which will each connect to the starbus)
                br_r12, br_r23, br_r31 =
                    transformer["R1-2"], transformer["R2-3"], transformer["R3-1"]
                br_x12, br_x23, br_x31 =
                    transformer["X1-2"], transformer["X2-3"], transformer["X3-1"]

                # Unit Transformations
                if transformer["CZ"] == 3  # "for transformer load loss in watts and impedance magnitude in pu on a specified MVA base and winding voltage base."
                    # In device base
                    br_r12 *= PSSE_MICRO_UNIT_SCALE / sub_data["base_power_12"]
                    br_r23 *= PSSE_MICRO_UNIT_SCALE / sub_data["base_power_23"]
                    br_r31 *= PSSE_MICRO_UNIT_SCALE / sub_data["base_power_31"]

                    br_x12 = sqrt(br_x12^2 - br_r12^2)
                    br_x23 = sqrt(br_x23^2 - br_r23^2)
                    br_x31 = sqrt(br_x31^2 - br_r31^2)
                    # Unit Transformations
                elseif transformer["CZ"] == 1  # "for resistance and reactance in pu on system MVA base (transform to device base)"
                    # Winding bus voltage base on both sides: the power ratio alone.
                    br_r12 *= mva_ratio_12
                    br_x12 *= mva_ratio_12
                    br_r23 *= mva_ratio_23
                    br_x23 *= mva_ratio_23
                    br_r31 *= mva_ratio_31
                    br_x31 *= mva_ratio_31
                end
                # CZ == 2: "for resistance and reactance in pu on winding base"; the
                # impedance is already expressed on the winding-pair base, so no
                # conversion is applied (passthrough is correct per the PSS/E convention).

                # Compute primary,secondary, tertiary impedances in system base, then convert to base power of appropriate winding
                br_r12_sysbase = br_r12 / mva_ratio_12
                br_x12_sysbase = br_x12 / mva_ratio_12
                br_r23_sysbase = br_r23 / mva_ratio_23
                br_x23_sysbase = br_x23 / mva_ratio_23
                br_r31_sysbase = br_r31 / mva_ratio_31
                br_x31_sysbase = br_x31 / mva_ratio_31
                # See "Power System Stability and Control", ISBN: 0-07-035958-X, Eq. 6.72
                Zr_p = 1 / 2 * (br_r12_sysbase - br_r23_sysbase + br_r31_sysbase)
                Zr_s = 1 / 2 * (br_r23_sysbase - br_r31_sysbase + br_r12_sysbase)
                Zr_t = 1 / 2 * (br_r31_sysbase - br_r12_sysbase + br_r23_sysbase)
                Zx_p = 1 / 2 * (br_x12_sysbase - br_x23_sysbase + br_x31_sysbase)
                Zx_s = 1 / 2 * (br_x23_sysbase - br_x31_sysbase + br_x12_sysbase)
                Zx_t = 1 / 2 * (br_x31_sysbase - br_x12_sysbase + br_x23_sysbase)

                # See PSSE Manual (Section 1.15.1 "Three-Winding Transformer Notes" of Data Formats file)
                zero_names = []
                if isapprox(Zx_p, 0.0; atol = eps(Float32))
                    push!(zero_names, "primary")
                    Zx_p = ZERO_IMPEDANCE_REACTANCE_THRESHOLD
                end
                if isapprox(Zx_s, 0.0; atol = eps(Float32))
                    push!(zero_names, "secondary")
                    Zx_s = ZERO_IMPEDANCE_REACTANCE_THRESHOLD
                end
                if isapprox(Zx_t, 0.0; atol = eps(Float32))
                    push!(zero_names, "tertiary")
                    Zx_t = ZERO_IMPEDANCE_REACTANCE_THRESHOLD
                end
                if !isempty(zero_names)
                    @info "Zero impedance reactance detected in 3W Transformer $(transformer["NAME"]) for winding(s): $(join(zero_names, ", ")). Setting to threshold value $(ZERO_IMPEDANCE_REACTANCE_THRESHOLD)."
                end

                Zr_p *= mva_ratio_12
                Zx_p *= mva_ratio_12
                Zr_s *= mva_ratio_23
                Zx_s *= mva_ratio_23
                Zr_t *= mva_ratio_31
                Zx_t *= mva_ratio_31

                sub_data["name"] = transformer["NAME"]
                sub_data["bus_primary"] = bus_id1
                sub_data["bus_secondary"] = bus_id2
                sub_data["bus_tertiary"] = bus_id3
                sub_data["source_id"] = [
                    "transformer3w",
                    transformer["I"],
                    transformer["J"],
                    transformer["K"],
                    transformer["CKT"],
                ]

                sub_data["available"] = false
                if transformer["STAT"] != 0
                    sub_data["available"] = true
                end

                sub_data["available_primary"] = true
                sub_data["available_secondary"] = true
                sub_data["available_tertiary"] = true

                if transformer["STAT"] == 2
                    sub_data["available_secondary"] = false
                end

                if transformer["STAT"] == 3
                    sub_data["available_tertiary"] = false
                end

                if transformer["STAT"] == 4
                    sub_data["available_primary"] = false
                end

                if transformer["STAT"] == 0
                    sub_data["available_primary"] = false
                    sub_data["available_secondary"] = false
                    sub_data["available_tertiary"] = false
                end

                sub_data["star_bus"] = starbus_id

                sub_data["active_power_flow_primary"] = 0.0
                sub_data["reactive_power_flow_primary"] = 0.0
                sub_data["active_power_flow_secondary"] = 0.0
                sub_data["reactive_power_flow_secondary"] = 0.0
                sub_data["active_power_flow_tertiary"] = 0.0
                sub_data["reactive_power_flow_tertiary"] = 0.0

                sub_data["r_primary"] = Zr_p
                sub_data["x_primary"] = Zx_p
                sub_data["r_secondary"] = Zr_s
                sub_data["x_secondary"] = Zx_s
                sub_data["r_tertiary"] = Zr_t
                sub_data["x_tertiary"] = Zx_t

                if pm_data["source_version"] ∈ PSSE_LEGACY_RATING_VERSIONS
                    rating_keys = i -> ("RATA$i", "RATB$i", "RATC$i")
                elseif pm_data["source_version"] ∈ PSSE_TWELVE_RATING_VERSIONS
                    rating_keys = i -> ("RATE$(i)1", "RATE$(i)2", "RATE$(i)3")
                else
                    error(
                        "Unsupported PSS(R)E source version: $(pm_data["source_version"])",
                    )
                end
                # Each winding's A/B/C ratings map to `rating`/`rating_b`/`rating_c`, as they
                # do to `rate_a`/`rate_b`/`rate_c` on a 2W transformer. A zero B or C rating
                # means no limit, so its key is left out.
                for (i, winding) in WINDING_NAMES
                    rate_a, rate_b, rate_c = (transformer[key] for key in rating_keys(i))
                    sub_data["rating_$winding"] = rate_a
                    iszero(rate_b) || (sub_data["rating_b_$winding"] = rate_b)
                    iszero(rate_c) || (sub_data["rating_c_$winding"] = rate_c)
                end

                sub_data["r_12"] = br_r12
                sub_data["x_12"] = br_x12
                sub_data["r_23"] = br_r23
                sub_data["x_23"] = br_x23
                sub_data["r_31"] = br_r31
                sub_data["x_31"] = br_x31
                if transformer["CM"] == 1
                    # Transform admittance to device per unit
                    mva_ratio_12 = sub_data["base_power_12"] / pm_data["baseMVA"]
                    sub_data["g"] = transformer["MAG1"] / mva_ratio_12
                    sub_data["b"] = transformer["MAG2"] / mva_ratio_12
                else # CM=2: MAG1 are no load loss in Watts and MAG2 is the exciting current in pu, in device base.
                    @assert transformer["CM"] == 2
                    G_pu, B_pu = _transformer_mag_pu_conversion(
                        transformer,
                        sub_data,
                        sub_data["base_power_12"],
                        _get_bus_value(transformer["I"], "base_kv", pm_data),
                    )
                    sub_data["g"] = G_pu
                    sub_data["b"] = B_pu
                end
                # If CM = 1 & MAG2 != 0 -> MAG2 < 0
                # If CM = 2 & MAG2 != 0 -> MAG2 > 0

                sub_data["primary_correction_table"] = transformer["TAB1"]
                sub_data["secondary_correction_table"] = transformer["TAB2"]
                sub_data["tertiary_correction_table"] = transformer["TAB3"]

                sub_data["primary_phase_shift_angle"] = transformer["ANG1"] * pi / 180.0
                sub_data["secondary_phase_shift_angle"] = transformer["ANG2"] * pi / 180.0
                sub_data["tertiary_phase_shift_angle"] = transformer["ANG3"] * pi / 180.0

                windv1 = transformer["WINDV1"]
                windv2 = transformer["WINDV2"]
                windv3 = transformer["WINDV3"]

                windv1 = apply_tap_correction!(
                    windv1,
                    transformer,
                    "COD1",
                    "RMI1",
                    "RMA1",
                    "NTP1",
                    transformer["CW"],
                    "primary",
                )
                windv2 = apply_tap_correction!(
                    windv2,
                    transformer,
                    "COD2",
                    "RMI2",
                    "RMA2",
                    "NTP2",
                    transformer["CW"],
                    "secondary",
                )
                windv3 = apply_tap_correction!(
                    windv3,
                    transformer,
                    "COD3",
                    "RMI3",
                    "RMA3",
                    "NTP3",
                    transformer["CW"],
                    "tertiary",
                )

                # Maps each winding's turns ratio in CW units onto its per-unit ratio, so
                # that winding's RMA/RMI bracket its turns ratio in the same units.
                winding_buses = (transformer["I"], transformer["J"], transformer["K"])
                turns_ratio_scales = ntuple(3) do i
                    transformer["CW"] == 1 && return 1.0
                    bus_base_kv = _get_bus_value(winding_buses[i], "base_kv", pm_data)
                    transformer["CW"] == 2 && return 1.0 / bus_base_kv
                    @assert transformer["CW"] == 3
                    nomv = transformer["NOMV$i"]
                    return iszero(nomv) ? 1.0 : nomv / bus_base_kv
                end
                for (i, windv) in enumerate((windv1, windv2, windv3))
                    sub_data["$(WINDING_NAMES[i])_turns_ratio"] =
                        windv * turns_ratio_scales[i]
                end
                sub_data["circuit"] = strip(transformer["CKT"])
                sub_data["COD1"] = transformer["COD1"]
                sub_data["COD2"] = transformer["COD2"]
                sub_data["COD3"] = transformer["COD3"]
                for i in 1:3
                    sub_data["CONT$i"] = transformer["CONT$i"]
                    sub_data["RMI$i"], sub_data["RMA$i"] =
                        _tap_ratio_limits(transformer, i, turns_ratio_scales[i])
                    sub_data["VMA$i"] = transformer["VMA$i"]
                    sub_data["VMI$i"] = transformer["VMI$i"]
                    sub_data["RM_PRESENT$i"] = transformer["RM_PRESENT$i"]
                    sub_data["VM_PRESENT$i"] = transformer["VM_PRESENT$i"]
                    sub_data["NTP$i"] = transformer["NTP$i"]
                end

                sub_data["ext"] = Dict{String, Any}(
                    "psse_name" => transformer["NAME"],
                    "CW" => transformer["CW"],
                    "CZ" => transformer["CZ"],
                    "CM" => transformer["CM"],
                    "MAG1" => transformer["MAG1"],
                    "MAG2" => transformer["MAG2"],
                    "VMSTAR" => transformer["VMSTAR"],
                    "ANSTAR" => transformer["ANSTAR"],
                    "NOMV1" => transformer["NOMV1"],
                    "NOMV2" => transformer["NOMV2"],
                    "NOMV3" => transformer["NOMV3"],
                )
                _import_transformer_psse_metadata!(sub_data["ext"], transformer)
                _import_three_winding_metered_ends!(sub_data["ext"], transformer, identity)

                for prefix in TRANSFORMER3W_PARAMETER_NAMES
                    for i in 1:length(WINDING_NAMES)
                        key = "$prefix$i"
                        if pm_data["source_version"] ∈ PSSE_LEGACY_RATING_VERSIONS
                            sub_data["ext"][key] = transformer[key]
                        else
                            continue
                        end
                    end
                end

                for suffix in ["1-2", "2-3", "3-1"]
                    sub_data["ext"]["R$suffix"] = transformer["R$suffix"]
                    sub_data["ext"]["X$suffix"] = transformer["X$suffix"]
                end

                for winding in 1:3, i in 4:12
                    rate_key = "RATE$winding$i"
                    if haskey(transformer, rate_key)
                        sub_data["ext"][rate_key] = pop!(transformer, rate_key)
                    end
                end

                sub_data["index"] = length(pm_data["3w_transformer"]) + 1

                if import_all
                    _import_remaining_keys!(
                        sub_data,
                        transformer;
                        exclude = [
                            "NAME",
                            "STAT",
                            "MAG1",
                            "MAG2",
                            "WINDV1",
                            "WINDV2",
                            "WINDV3",
                        ],
                    )
                end
                transformer3W_isolated_bus_modifications!(pm_data, sub_data)
                push!(pm_data["3w_transformer"], sub_data)

                starbus_id += 1 # after adding the 1st 3WT, increase the counter
            end
        end
    end
    return
end

"""PSS(R)E two-terminal DC `MDC` control-mode codes, in the schema's `LCCControlMode`
spelling: 0 blocked, 1 power, 2 current. Exhaustive on purpose: an unknown code errors
rather than landing in a default mode, the same posture as
`_switched_admittance_control_mode` for switched shunts."""
function _lcc_control_mode(code::Integer, name)
    code == 0 && return "BLOCKED"
    code == 1 && return "POWER"
    code == 2 && return "CURRENT"
    throw(
        DataFormatError(
            "DC line $name: unsupported two-terminal DC MDC control mode=$code",
        ),
    )
end

"""
DC voltage base (kV) of a VSC line: the DCSET of its DC-voltage-controlling converter. An
in-service line with a zero DCSET has no base to per-unitize on and is rejected; an
out-of-service one falls back to the converter's AC bus base kV.
"""
function _vsc_dc_voltage_base(
    name::AbstractString,
    controlling_bus::Dict,
    in_service::Bool,
    ac_base_kv::Real,
)
    dcset = controlling_bus["DCSET"]
    if !iszero(dcset)
        return dcset
    end
    if in_service
        throw(
            ArgumentError(
                "VSC line $name: the DC-voltage-controlling converter at bus $(controlling_bus["IBUS"]) has DCSET = 0; its scheduled DC voltage (kV) cannot be 0.",
            ),
        )
    end
    @warn "VSC line $name is out of service with a zero DC voltage schedule; using rated_dc_voltage = $ac_base_kv kV."
    return Float64(ac_base_kv)
end

"""
DC voltage base and scheduled flow of a VSC line, taken from the converter that controls
DC voltage (TYPE = 1). PSS/E keeps out-of-service lines (MDC = 0, or a converter with
TYPE = 0) in the file with no controlling converter, so such a line is kept as unavailable
with placeholder setpoints instead of aborting the parse: the largest |DCSET| as the
voltage base (the converter's AC base kV when both are zero) and zero scheduled flow.
"""
function _vsc_voltage_base_and_flow(
    name::AbstractString,
    from_bus::Dict,
    to_bus::Dict,
    in_service::Bool,
    ac_base_kv::Real,
)
    from_controls = from_bus["TYPE"] == 1
    to_controls = to_bus["TYPE"] == 1
    if from_controls && !to_controls
        return (
            _vsc_dc_voltage_base(name, from_bus, in_service, ac_base_kv),
            to_bus["DCSET"],
        )
    elseif !from_controls && to_controls
        return (
            _vsc_dc_voltage_base(name, to_bus, in_service, ac_base_kv),
            -from_bus["DCSET"],
        )
    elseif from_controls && to_controls
        error(
            "Exactly one converter in converter $name must control DC voltage (TYPE = 1).",
        )
    elseif in_service
        error("At least one converter in converter $name must set a voltage control.")
    end
    base_voltage = max(abs(from_bus["DCSET"]), abs(to_bus["DCSET"]))
    if base_voltage == 0.0
        base_voltage = Float64(ac_base_kv)
    end
    @warn "VSC line $name is out of service and no converter controls DC voltage; keeping it as unavailable with rated_dc_voltage = $base_voltage kV and zero scheduled flow."
    return (base_voltage, 0.0)
end

"""
Impedance base (ohms) that a two-terminal LCC line's DC-circuit resistance is per-unitized on:
`VSCHD^2 / baseMVA`, the DC voltage schedule's base. RDC belongs to the DC circuit, not the AC
commutating base (EBASR) used for the converter branches. A blocked line (MDC=0) carries no DC
voltage schedule, so its inert resistance falls back to the rectifier AC base.
"""
function _lcc_dc_impedance_base(
    scheduled_dc_voltage::Real,
    rectifier_base_voltage::Real,
    base_mva::Real,
)
    if iszero(scheduled_dc_voltage)
        return rectifier_base_voltage^2 / base_mva
    end
    return scheduled_dc_voltage^2 / base_mva
end

"""
    _psse2pm_dcline!(pm_data, pti_data, import_all, nb)

Parses PSS(R)E-style Two-Terminal and VSC DC Lines data into a PowerModels
compatible Dict structure by first converting them to a simple DC Line Model.
For Two-Terminal DC lines, "source_id" is given by `["IPR", "IPI", "NAME"]` in the
PSS(R)E Two-Terminal DC specification. For Voltage Source Converters, "source_id"
is given by `["IBUS1", "IBUS2", "NAME"]`, where "IBUS1" is "IBUS" of the first
converter bus, and "IBUS2" is the "IBUS" of the second converter bus, in the
PSS(R)E Voltage Source Converter specification.

"""
function _psse2pm_dcline!(pm_data::Dict, pti_data::Dict, import_all::Bool, nb)
    @info "Parsing PSS(R)E Two-Terminal and VSC DC line data into a PowerModels Dict..."
    pm_data["dcline"] = []
    pm_data["vscline"] = []
    baseMVA = pm_data["baseMVA"]

    if haskey(pti_data, "TWO-TERMINAL DC")
        for dcline in pti_data["TWO-TERMINAL DC"]
            sub_data = Dict{String, Any}()

            # Unit conversions?
            power_demand =
                if dcline["MDC"] == 1
                    abs(dcline["SETVL"])
                elseif dcline["MDC"] == 2
                    abs(dcline["SETVL"] * dcline["VSCHD"] / 1000) # Amp * V
                else
                    0
                end

            sub_data["transfer_setpoint"] = dcline["SETVL"]

            sub_data["name"] = if pm_data["source_version"] == "30"
                string(dcline["I"])
            else
                strip(dcline["NAME"], ['"', '\''])
            end
            rectifier_bus = dcline["IPR"]
            inverter_bus = dcline["IPI"]
            sub_data["f_bus"] =
                _nb_target(nb, rectifier_bus, "D", nothing, sub_data["name"])
            sub_data["t_bus"] = _nb_target(nb, inverter_bus, "D", nothing, sub_data["name"])
            if !haskey(pm_data["bus"], sub_data["f_bus"]) ||
               !haskey(pm_data["bus"], sub_data["t_bus"])
                @warn "Two-terminal DC line between buses $(sub_data["f_bus"]) and $(sub_data["t_bus"]) references a bus not present in the BUS data. Skipping."
                continue
            end
            if pm_data["has_isolated_type_buses"]
                push!(pm_data["connected_buses"], sub_data["f_bus"])
                push!(pm_data["connected_buses"], sub_data["t_bus"])
            end

            # `MDC` is three-valued; a blocked line (0) is neither power- nor
            # current-controlled, so it is carried as its own mode rather than folded into
            # `available = false` alone.
            sub_data["control_mode"] = _lcc_control_mode(dcline["MDC"], sub_data["name"])
            sub_data["available"] = dcline["MDC"] != 0
            sub_data["br_status"] = sub_data["available"]

            sub_data["scheduled_dc_voltage"] = dcline["VSCHD"]
            rectifier_base_voltage = dcline["EBASR"]
            if rectifier_base_voltage == 0
                throw(
                    ArgumentError(
                        "DC line $(sub_data["name"]): Rectifier base voltage EBASER cannot be 0",
                    ),
                )
            end
            if iszero(dcline["VSCHD"]) && sub_data["available"]
                throw(
                    ArgumentError(
                        "DC line $(sub_data["name"]): Scheduled DC voltage VSCHD cannot be 0",
                    ),
                )
            end
            sub_data["rectifier_bridges"] = dcline["NBR"]
            sub_data["rectifier_rc"] = dcline["RCR"]
            sub_data["rectifier_xc"] = dcline["XCR"]
            sub_data["rectifier_base_voltage"] = rectifier_base_voltage

            inverter_base_voltage = dcline["EBASI"]
            if inverter_base_voltage == 0
                throw(
                    ArgumentError(
                        "DC line $(sub_data["name"]): Inverter base voltage EBASI cannot be 0",
                    ),
                )
            end
            sub_data["inverter_bridges"] = dcline["NBI"]
            sub_data["inverter_rc"] = dcline["RCI"]
            sub_data["inverter_xc"] = dcline["XCI"]
            sub_data["inverter_base_voltage"] = inverter_base_voltage

            sub_data["switch_mode_voltage"] = dcline["VCMOD"]
            sub_data["compounding_resistance"] = dcline["RCOMP"]
            sub_data["min_compounding_voltage"] = dcline["DCVMIN"]

            sub_data["rectifier_transformer_ratio"] = dcline["TRR"]
            sub_data["rectifier_tap_setting"] = dcline["TAPR"]
            sub_data["rectifier_tap_limits"] = (min = dcline["TMNR"], max = dcline["TMXR"])
            sub_data["rectifier_tap_step"] = dcline["STPR"]

            sub_data["inverter_transformer_ratio"] = dcline["TRI"]
            sub_data["inverter_tap_setting"] = dcline["TAPI"]
            sub_data["inverter_tap_limits"] = (min = dcline["TMNI"], max = dcline["TMXI"])
            sub_data["inverter_tap_step"] = dcline["STPI"]

            sub_data["loss0"] = 0.0
            sub_data["loss1"] = 0.0

            sub_data["pf"] = power_demand
            sub_data["active_power_flow"] = sub_data["pf"]
            sub_data["pt"] = power_demand
            sub_data["qf"] = 0.0
            sub_data["qt"] = 0.0
            delete!(dcline, "IPR")
            delete!(dcline, "IPI")
            sub_data["vf"] = _get_bus_value(sub_data["f_bus"], "vm", pm_data)
            sub_data["vt"] = _get_bus_value(sub_data["t_bus"], "vm", pm_data)

            sub_data["pminf"] = 0.0
            sub_data["pmaxf"] = dcline["SETVL"] > 0 ? power_demand : -power_demand
            sub_data["pmint"] = pop!(dcline, "SETVL") > 0 ? -power_demand : power_demand
            sub_data["pmaxt"] = 0.0

            anmn = []
            for key in ["ANMNR", "ANMNI"]
                if abs(dcline[key]) <= 90.0
                    push!(anmn, dcline[key])
                else
                    push!(anmn, 0)
                    @info("$key outside reasonable limits, setting to 0 degress")
                end
            end
            sub_data["rectifier_delay_angle_limits"] =
                (min = deg2rad(anmn[1]), max = deg2rad(dcline["ANMXR"]))
            sub_data["inverter_extinction_angle_limits"] =
                (min = deg2rad(anmn[2]), max = deg2rad(dcline["ANMXI"]))

            sub_data["rectifier_delay_angle"] = deg2rad(anmn[1])
            sub_data["inverter_extinction_angle"] = deg2rad(anmn[2])

            sub_data["qmaxf"] = 0.0
            sub_data["qmaxt"] = 0.0
            sub_data["qminf"] =
                -max(abs(sub_data["pminf"]), abs(sub_data["pmaxf"])) * cosd(anmn[1])
            sub_data["qmint"] =
                -max(abs(sub_data["pmint"]), abs(sub_data["pmaxt"])) * cosd(anmn[2])

            sub_data["active_power_limits_from"] =
                (min = sub_data["pminf"], max = sub_data["pmaxf"])
            sub_data["active_power_limits_to"] =
                (min = sub_data["pmint"], max = sub_data["pmaxt"])
            sub_data["reactive_power_limits_from"] =
                (min = sub_data["qminf"], max = sub_data["qmaxf"])
            sub_data["reactive_power_limits_to"] =
                (min = sub_data["qmint"], max = sub_data["qmaxt"])

            # Impedances stay in ohms: downstream per-unitizes RDC on VSCHD and the
            # converter fields on EBASR/EBASI.
            sub_data["rectifier_capacitor_reactance"] = dcline["XCAPR"]
            sub_data["inverter_capacitor_reactance"] = dcline["XCAPI"]
            sub_data["r"] = dcline["RDC"]

            if pm_data["source_version"] == "30"
                sub_data["ext"] = Dict{String, Any}(
                    "psse_name" => dcline["I"],
                )
            elseif pm_data["source_version"] ∈ ("32", "33")
                sub_data["ext"] = Dict{String, Any}(
                    "psse_name" => dcline["NAME"],
                )
            elseif pm_data["source_version"] ∈ PSSE_TWELVE_RATING_VERSIONS
                sub_data["ext"] = Dict{String, Any}(
                    "NDR" => dcline["NDR"],
                    "NDI" => dcline["NDI"],
                )
            else
                error("Unsupported PSS(R)E source version: $(pm_data["source_version"])")
            end
            meter = uppercase(strip(dcline["METER"]))
            if meter == "R"
                sub_data["ext"]["metered_end"] = "from"
            elseif meter == "I"
                sub_data["ext"]["metered_end"] = "to"
            else
                throw(
                    DataFormatError(
                        "Two-terminal DC line $(sub_data["name"]) has METER=$(repr(dcline["METER"])); expected R or I",
                    ),
                )
            end

            sub_data["source_id"] = [
                "two-terminal dc",
                rectifier_bus,
                inverter_bus,
                if pm_data["source_version"] == "30"
                    pop!(dcline, "I")
                else
                    pop!(dcline, "NAME")
                end,
            ]
            sub_data["index"] = length(pm_data["dcline"]) + 1

            if import_all
                _import_remaining_keys!(sub_data, dcline)
            end
            branch_isolated_bus_modifications!(pm_data, sub_data)
            push!(pm_data["dcline"], sub_data)
        end
    end

    if haskey(pti_data, "VOLTAGE SOURCE CONVERTER")
        for dcline in pti_data["VOLTAGE SOURCE CONVERTER"]
            # Converter buses : is the distinction between ac and dc side meaningful?
            from_bus, to_bus = dcline["CONVERTER BUSES"]

            # PowerWorld conversion from PTI to matpower seems to create two
            # artificial generators from a VSC, but it is not clear to me how
            # the value of "pg" is determined and adds shunt to the DC-side bus.
            sub_data = Dict{String, Any}()
            sub_data["name"] = strip(dcline["NAME"], ['"', '\''])

            # VSC intended to be one or bi-directional?
            sub_data["f_bus"] =
                _nb_target(nb, from_bus["IBUS"], "V", nothing, sub_data["name"])
            sub_data["t_bus"] =
                _nb_target(nb, to_bus["IBUS"], "V", nothing, sub_data["name"])
            sub_data["base_voltage_from"] =
                _get_bus_value(sub_data["f_bus"], "base_kv", pm_data)
            sub_data["base_voltage_to"] =
                _get_bus_value(sub_data["t_bus"], "base_kv", pm_data)
            if pm_data["has_isolated_type_buses"]
                push!(pm_data["connected_buses"], sub_data["f_bus"])
                push!(pm_data["connected_buses"], sub_data["t_bus"])
            end
            sub_data["br_status"] =
                if dcline["MDC"] == 0 ||
                   from_bus["TYPE"] == 0 ||
                   to_bus["TYPE"] == 0
                    0
                else
                    1
                end
            sub_data["available"] = sub_data["br_status"] != 0

            sub_data["dc_voltage_control_from"] = from_bus["TYPE"] == 1
            sub_data["dc_voltage_control_to"] = to_bus["TYPE"] == 1
            sub_data["ac_voltage_control_from"] = from_bus["MODE"] == 1
            sub_data["ac_voltage_control_to"] = to_bus["MODE"] == 1

            (base_voltage, flow_setpoint) = _vsc_voltage_base_and_flow(
                sub_data["name"],
                from_bus,
                to_bus,
                sub_data["available"],
                sub_data["base_voltage_from"],
            )

            # PSY documents dc_setpoint_from/to as p.u. of rated_dc_voltage for the
            # DC-voltage-controlling side (TYPE = 1), and p.u. of baseMVA otherwise.
            sub_data["rated_dc_voltage"] = base_voltage
            sub_data["dc_setpoint_from"] =
                if from_bus["TYPE"] == 1
                    from_bus["DCSET"] / base_voltage
                else
                    from_bus["DCSET"] / baseMVA
                end
            sub_data["dc_setpoint_to"] =
                if to_bus["TYPE"] == 1
                    to_bus["DCSET"] / base_voltage
                else
                    to_bus["DCSET"] / baseMVA
                end
            sub_data["ac_setpoint_from"] = from_bus["ACSET"]
            sub_data["ac_setpoint_to"] = to_bus["ACSET"]

            # ALOSS is the constant loss in kW: /1000 -> MW, /baseMVA -> p.u. MINLOSS is a
            # floor of the total loss, max(ALOSS + BLOSS * I, MINLOSS), and is not modelled.
            # BLOSS is kW per DC ampere, so its p.u. slope is per p.u. current, not per
            # p.u. power: P_loss[MW] = BLOSS * I_A / 1000 with
            # I_A = I_pu * 1000 * baseMVA / base_kV, giving P_loss[p.u.] = (BLOSS / base_kV) * I_pu.
            sub_data["converter_loss_from"] = LinearCurve(
                from_bus["BLOSS"] / base_voltage,
                from_bus["ALOSS"] / (1000.0 * baseMVA),
            )
            sub_data["converter_loss_to"] = LinearCurve(
                to_bus["BLOSS"] / base_voltage,
                to_bus["ALOSS"] / (1000.0 * baseMVA),
            )

            if from_bus["MINLOSS"] > from_bus["ALOSS"] ||
               to_bus["MINLOSS"] > to_bus["ALOSS"]
                @warn "VSC line $(sub_data["name"]): the MINLOSS floor is not modelled. \
                       From converter: MINLOSS = $(from_bus["MINLOSS"]) kW, ALOSS = \
                       $(from_bus["ALOSS"]) kW. To converter: MINLOSS = \
                       $(to_bus["MINLOSS"]) kW, ALOSS = $(to_bus["ALOSS"]) kW."
            end

            sub_data["pf"] = 0.0
            sub_data["pt"] = 0.0

            sub_data["qf"] = 0.0
            sub_data["qt"] = 0.0

            sub_data["qminf"] = from_bus["MINQ"] / baseMVA
            sub_data["qmaxf"] = from_bus["MAXQ"] / baseMVA
            sub_data["qmint"] = to_bus["MINQ"] / baseMVA
            sub_data["qmaxt"] = to_bus["MAXQ"] / baseMVA

            PTI_INF = 9999.0

            sub_data["rating_from"] =
                from_bus["SMAX"] == 0.0 ? PTI_INF : from_bus["SMAX"] / baseMVA
            sub_data["rating_to"] =
                to_bus["SMAX"] == 0.0 ? PTI_INF : to_bus["SMAX"] / baseMVA
            sub_data["rating"] = min(sub_data["rating_from"], sub_data["rating_to"])
            # Currents stay in A here and are converted to kA when stored, so "no limit"
            # is 1000 * PTI_INF A = 9999 kA. Keep in sync by hand with the "no limit"
            # current default of the consuming data model (9999 kA).
            PTI_INF_CURRENT = 1000.0 * PTI_INF
            sub_data["max_dc_current_from"] =
                from_bus["IMAX"] == 0.0 ? PTI_INF_CURRENT : from_bus["IMAX"]
            sub_data["max_dc_current_to"] =
                to_bus["IMAX"] == 0.0 ? PTI_INF_CURRENT : to_bus["IMAX"]
            sub_data["power_factor_weighting_fraction_from"] = from_bus["PWF"]
            sub_data["power_factor_weighting_fraction_to"] = to_bus["PWF"]
            qmax_from = max(abs(sub_data["qminf"]), abs(sub_data["qmaxf"]))
            qmax_to = max(abs(sub_data["qmint"]), abs(sub_data["qmaxt"]))
            sub_data["pmaxf"] = sqrt(sub_data["rating_from"]^2 - qmax_from^2)
            sub_data["pmaxt"] = sqrt(sub_data["rating_to"]^2 - qmax_to^2)
            sub_data["pminf"] = -sub_data["pmaxf"]
            sub_data["pmint"] = -sub_data["pmaxt"]

            sub_data["r"] = dcline["RDC"]
            sub_data["pf"] = flow_setpoint / baseMVA
            sub_data["if"] = 1000.0 * (flow_setpoint / base_voltage)

            sub_data["regulated_bus_number_from"] = _nb_regulated_bus(
                nb,
                from_bus["REMOT"],
                get(from_bus, "NREG", 0),
                from_bus["IBUS"],
                sub_data["f_bus"],
            )
            sub_data["regulated_bus_number_to"] = _nb_regulated_bus(
                nb,
                to_bus["REMOT"],
                get(to_bus, "NREG", 0),
                to_bus["IBUS"],
                sub_data["t_bus"],
            )

            sub_data["ext"] = Dict{String, Any}(
                "REMOT_FROM" => from_bus["REMOT"],
                "REMOT_TO" => to_bus["REMOT"],
                "NREG_FROM" => get(from_bus, "NREG", 0),
                "NREG_TO" => get(to_bus, "NREG", 0),
                "RMPCT_FROM" => from_bus["RMPCT"],
                "RMPCT_TO" => to_bus["RMPCT"],
                "ALOSS_FROM" => from_bus["ALOSS"],
                "ALOSS_TO" => to_bus["ALOSS"],
                "MINLOSS_FROM" => from_bus["MINLOSS"],
                "MINLOSS_TO" => to_bus["MINLOSS"],
                "TYPE_FROM" => from_bus["TYPE"],
                "TYPE_TO" => to_bus["TYPE"],
                "MODE_FROM" => from_bus["MODE"],
                "MODE_TO" => to_bus["MODE"],
                "RDC" => dcline["RDC"],
            )

            sub_data["source_id"] =
                ["vsc dc", from_bus["IBUS"], to_bus["IBUS"], dcline["NAME"]]
            sub_data["index"] = length(pm_data["vscline"]) + 1

            if import_all
                _import_remaining_keys!(sub_data, dcline)

                for cb in sub_data["converter buses"]
                    for (k, v) in cb
                        cb[lowercase(k)] = v
                        delete!(cb, k)
                    end
                end
            end
            branch_isolated_bus_modifications!(pm_data, sub_data)
            push!(pm_data["vscline"], sub_data)
        end
    end
end

function _psse2pm_facts!(pm_data::Dict, pti_data::Dict, import_all::Bool, nb)
    @info "Parsing PSS(R)E FACTs devices data into a PowerModels Dict..."
    pm_data["facts"] = []

    if haskey(pti_data, "FACTS CONTROL DEVICE")
        @info "FACTS devices are parsed as their shunt (STATCOM) half; a series link is kept only when bypassed (MODE 2) or at constant impedance (MODE 3)"
        for facts in pti_data["FACTS CONTROL DEVICE"]
            sub_data = Dict{String, Any}()

            sub_data["name"] = if pm_data["source_version"] == "30"
                string(facts["N"])
            else
                strip(facts["NAME"], ['"', '\''])
            end
            sub_data["control_mode"] = facts["MODE"]

            # Sending end bus I and terminal end bus J, each routed by its own "A"
            # TERMINAL record. J = 0 marks a device with no series element.
            sub_data["bus"] = _nb_target(nb, facts["I"], "A", nothing, sub_data["name"])
            if iszero(facts["J"])
                sub_data["tbus"] = facts["J"]
            else
                sub_data["tbus"] =
                    _nb_target(nb, facts["J"], "A", nothing, sub_data["name"])
            end
            sub_data["available"] = _determine_injector_status(
                facts,
                pm_data,
                sub_data["bus"],
                "MODE",
                "candidate_isolated_to_pq_buses",
                "FACTS device $(sub_data["name"])",
            )

            sub_data["voltage_setpoint"] = facts["VSET"]
            sub_data["max_shunt_current"] = facts["SHMX"]
            # The series link: its impedance under MODE 3 (pu), and its current limit (MVA).
            sub_data["series_r"] = facts["SET1"]
            sub_data["series_x"] = facts["SET2"]
            sub_data["max_series_current"] = facts["IMX"]

            # % of MVAr required to hold voltage at sending bus
            if facts["RMPCT"] < 0
                @warn "% MVAr required must me positive."
            end

            sub_data["ext"] = Dict{String, Any}()

            if pm_data["source_version"] ∈ PSSE_TWELVE_RATING_VERSIONS
                sub_data["regulated_bus_number"] = _nb_regulated_bus(
                    nb,
                    facts["FCREG"],
                    facts["NREG"],
                    facts["I"],
                    sub_data["bus"],
                )
                sub_data["ext"]["NREG"] = facts["NREG"]
                sub_data["ext"]["MNAME"] = facts["MNAME"]
                sub_data["ext"]["RMPCT"] = facts["RMPCT"]
            elseif pm_data["source_version"] ∈ PSSE_LEGACY_RATING_VERSIONS
                # REMOT is absent from the v30 FACTS record layout (_FACTS_dtypes_v30)
                sub_data["regulated_bus_number"] = _nb_regulated_bus(
                    nb,
                    get(facts, "REMOT", 0),
                    0,
                    facts["I"],
                    sub_data["bus"],
                )
                sub_data["ext"] = Dict{String, Any}(
                    "J" => facts["J"],
                    "RMPCT" => facts["RMPCT"],
                )
            else
                error("Unsupported PSS(R)E source version: $(pm_data["source_version"])")
            end

            sub_data["source_id"] = ["facts", facts["I"], sub_data["name"]]
            sub_data["index"] = length(pm_data["facts"]) + 1

            if import_all
                _import_remaining_keys!(sub_data, facts)
            end
            push!(pm_data["facts"], sub_data)
        end
    end
    return
end

function _build_switch_breaker_sub_data(
    pm_data::Dict,
    dict_object::Dict,
    device_type::String,
    discrete_device_type::Int,
    index::Int,
    nb,
)
    sub_data = Dict{String, Any}()

    from_bus_number = pop!(dict_object, "I")
    to_bus_number = pop!(dict_object, "J")
    ckt = dict_object["CKT"]
    sub_data["f_bus"] =
        _nb_target(nb, from_bus_number, _BRANCH_TERMINAL_TYPES, to_bus_number, ckt)
    sub_data["t_bus"] =
        _nb_target(nb, to_bus_number, _BRANCH_TERMINAL_TYPES, from_bus_number, ckt)
    if pm_data["has_isolated_type_buses"]
        is_closed = get(dict_object, "STAT", get(dict_object, "ST", 0)) == 1
        for bus in (sub_data["f_bus"], sub_data["t_bus"])
            # An open switch does not connect an out-of-service bus.
            if is_closed || pm_data["bus"][bus]["bus_type"] != PM_BUS_TYPE_ISOLATED
                push!(pm_data["connected_buses"], bus)
            else
                push!(get!(() -> Set{Int}(), pm_data, "open_switch_buses"), bus)
            end
        end
    end

    sub_data["x"] = pop!(dict_object, "X")
    sub_data["active_power_flow"] = 0.0
    sub_data["reactive_power_flow"] = 0.0
    sub_data["psw"] = sub_data["active_power_flow"]
    sub_data["qsw"] = sub_data["reactive_power_flow"]
    sub_data["discrete_branch_type"] = discrete_device_type
    sub_data["ext"] = Dict{String, Any}()
    # Substation switching devices have no MET field.
    if haskey(dict_object, "MET")
        sub_data["ext"]["metered_end"] = _metered_end(dict_object["MET"])
    end

    if haskey(dict_object, "STAT")
        sub_data["state"] = pop!(dict_object, "STAT")
    elseif haskey(dict_object, "ST")
        sub_data["state"] = pop!(dict_object, "ST")
    else
        @warn "No STAT or ST field found in the data for switch/breaker. Assuming it is off."
        sub_data["state"] = 0.0
    end

    if pm_data["source_version"] ∈ PSSE_TWELVE_RATING_VERSIONS
        # SWITCHING DEVICE records (v34+ dedicated section) have no R field; legacy
        # BRANCH records parsed as switches/breakers (CKT starts with '@' or '*') do.
        sub_data["r"] = pop!(dict_object, "R", 0.0)
        sub_data["rating"] = pop!(dict_object, "RATE1")
        sub_data["rating_b"] = pop!(dict_object, "RATE2")
        sub_data["rating_c"] = pop!(dict_object, "RATE3")
        for i in 4:12
            rate_key = "RATE$i"
            if haskey(dict_object, rate_key)
                sub_data["ext"][rate_key] = pop!(dict_object, rate_key)
            end
        end
    else
        sub_data["r"] = pop!(dict_object, "R")
        sub_data["rating"] = pop!(dict_object, "RATEA")
        sub_data["rating_b"] = pop!(dict_object, "RATEB")
        sub_data["rating_c"] = pop!(dict_object, "RATEC")
    end

    sub_data["source_id"] =
        [device_type, from_bus_number, to_bus_number, dict_object["CKT"]]
    sub_data["index"] = index

    return sub_data
end

function _psse2pm_switch_breaker!(pm_data::Dict, pti_data::Dict, import_all::Bool, nb)
    @info "Parsing PSS(R)E Switches & Breakers data into a PowerModels Dict..."
    pm_data["breaker"] = []
    pm_data["switch"] = []
    pm_data["generic_connector"] = []
    mapping = Dict('@' => ("breaker", 1), '*' => ("switch", 0))
    mapping_v35 = Dict(1 => "generic_connector", 2 => "breaker", 3 => "switch")

    # Always check for legacy entries in PSSe 35 for switches and breakers set as @ or *
    if haskey(pti_data, "SWITCHES_AS_BRANCHES")
        for branch in pti_data["SWITCHES_AS_BRANCHES"]
            branch_init = first(branch["CKT"])

            # Check if character is in the mapping
            if haskey(mapping, branch_init)
                branch_type, discrete_branch_type = mapping[branch_init]

                # Before the builder pops "I"/"J": a BRANCH row routed here is a
                # switching device, which has no line shunt, so any GI/BI/GJ/BJ it
                # carries has to be relocated rather than dropped.
                _switching_device_line_shunts!(pm_data, branch, nb)

                sub_data = _build_switch_breaker_sub_data(
                    pm_data,
                    branch,
                    branch_type,
                    discrete_branch_type,
                    length(pm_data[branch_type]) + 1,
                    nb,
                )

                if import_all
                    _import_remaining_keys!(sub_data, branch)
                end
                branch_isolated_bus_modifications!(pm_data, sub_data)
                push!(pm_data[branch_type], sub_data)
            end
        end
    end

    if haskey(pti_data, "SWITCHING DEVICE")
        if pm_data["source_version"] ∈ PSSE_TWELVE_RATING_VERSIONS
            for switching_device in pti_data["SWITCHING DEVICE"]
                stype = switching_device["STYPE"]
                if !haskey(mapping_v35, stype)
                    @warn "Unsupported SWITCHING DEVICE STYPE=$stype. Skipping entry."
                    continue
                end
                device_type = mapping_v35[stype]
                discrete_branch_type =
                    device_type == "breaker" ? 1 : (device_type == "switch" ? 0 : 2)

                sub_data = _build_switch_breaker_sub_data(
                    pm_data,
                    switching_device,
                    device_type,
                    discrete_branch_type,
                    length(pm_data[device_type]) + 1,
                    nb,
                )

                if import_all
                    _import_remaining_keys!(sub_data, switching_device)
                end

                branch_isolated_bus_modifications!(pm_data, sub_data)
                push!(pm_data[device_type], sub_data)
            end
        else
            error("Unsupported PSS(R)E source version: $(pm_data["source_version"])")
        end
    end
    return
end

# PSS(R)E compares device identifiers stripped and case-folded.
_psse_id(id::AbstractString) = String(uppercase(strip(id)))
_psse_id(id) = _psse_id(string(id))

# PSS(R)E accepts either code on the TERMINAL record of an AC line or a two-winding
# transformer; each device tries its own code first.
const _BRANCH_TERMINAL_TYPES = ("B", "2")
const _TRANSFORMER_2W_TERMINAL_TYPES = ("2", "B")

function _segment_lookup(pm_data::Dict)
    lookup = Dict{Tuple{Int, Int}, Vector{Tuple{String, Int}}}()
    for section in ("branch", "switch", "breaker", "generic_connector")
        for element in pm_data[section]
            sid = element["source_id"]
            push!(
                get!(
                    lookup,
                    (min(sid[2], sid[3]), max(sid[2], sid[3])),
                    Tuple{String, Int}[],
                ),
                (section, element["index"]),
            )
        end
    end
    return lookup
end

function _psse2pm_multisection_line!(pm_data::Dict, pti_data::Dict, import_all::Bool)
    @info "Adding PSS(R)E Multi-section Lines data into the branches PowerModels Dict..."
    pm_data["multisection_line"] = []
    if !haskey(pti_data, "MULTI-SECTION LINE")
        return
    end
    # Match the segments on the bus numbers that the RAW file declares (source_id). Do not use
    # endpoints, because the function can route them to node-buses.
    lookup = _segment_lookup(pm_data)
    for multisec_line in pti_data["MULTI-SECTION LINE"]
        filter!(x -> x.second != "", multisec_line)
        f_bus = multisec_line["I"]
        t_bus = multisec_line["J"]
        id = multisec_line["ID"]
        dummy_buses = sort([
            (k, v) for (k, v) in multisec_line if startswith(k, "DUM") && v != ""
        ])
        all_buses = [f_bus; [x[2] for x in dummy_buses]; t_bus]
        segments = Vector{Any}()
        for ix in 1:(length(all_buses) - 1)
            a, b = all_buses[ix], all_buses[ix + 1]
            candidates = get(lookup, (min(a, b), max(a, b)), Tuple{String, Int}[])
            if isempty(candidates)
                @warn "Multi-section line $f_bus-$t_bus '$id': no branch or switching device between buses $a and $b. Omitting the line from \"multisection_line\"."
                continue
            elseif length(candidates) > 1
                @warn "Multi-section line $f_bus-$t_bus '$id': buses $a-$b have $(length(candidates)) parallel circuits, so the segment is ambiguous. Omitting the line from \"multisection_line\"."
                continue
            end
            section, index = only(candidates)
            push!(segments, [section, string(index)])
            segment = pm_data[section][index]
            ext = get(segment, "ext", Dict{String, Any}())
            ext["from_multisection"] = true
            ext["multisection_psse_entry"] = multisec_line
            segment["ext"] = ext
        end
        if length(segments) == length(all_buses) - 1
            push!(
                pm_data["multisection_line"],
                Dict{String, Any}(
                    "index" => length(pm_data["multisection_line"]) + 1,
                    "source_id" => ["multisection_line", f_bus, t_bus, id],
                    "segments" => segments,
                ),
            )
        end
    end
    return
end

function sort_values_by_key_prefix(imp_correction::Dict{String, <:Any}, prefix::String)
    sorted_values = [
        last(pair) for pair in sort(
            [
                (parse(Int, k[2:end]), v) for
                (k, v) in imp_correction if startswith(k, prefix)
            ];
            by = first,
        )
    ]

    first_non_zero_index = findfirst(x -> x != 0.0, reverse(sorted_values))
    sorted_values = sorted_values[1:(length(sorted_values) - first_non_zero_index + 1)]

    return sorted_values
end

function sort_values_by_key_prefix_v35(imp_correction::Dict{String, <:Any}, prefix::String)
    # For v35, we need to handle "Re(F1)", "Im(F1)" format
    sorted_values = [
        last(pair) for pair in sort(
            [
                (parse(Int, match(r"\d+", k).match), v) for
                (k, v) in imp_correction if startswith(k, prefix) && contains(k, r"\d+")
            ];
            by = first,
        )
    ]

    # Remove trailing zeros in IC data that indicate end of entry (0.00000,0.00000,0.00000)
    # Acoording to PSSE DataFormat Section 1.18. TIC Tables
    # Check if the last entry is all zeros across (T, Re(F), Im(F))
    while !isempty(sorted_values)
        last_index = length(sorted_values)
        keys_to_check = ["T$last_index", "Re(F$last_index)", "Im(F$last_index)"]

        if all(k -> haskey(imp_correction, k) && imp_correction[k] == 0.0, keys_to_check)
            pop!(sorted_values)
        else
            break
        end
    end

    return sorted_values
end

function _psse2pm_impedance_correction!(pm_data::Dict, pti_data::Dict, import_all::Bool)
    @info "Parsing PSS(R)E Transformer Impedance Correction Tables data into a PowerModels Dict..."

    pm_data["impedance_correction"] = []

    if haskey(pti_data, "IMPEDANCE CORRECTION")
        for imp_correction in pti_data["IMPEDANCE CORRECTION"]
            sub_data = Dict{String, Any}()

            sub_data["table_number"] = imp_correction["I"]

            is_v35 =
                any(k -> contains(k, "Re(F") || contains(k, "Im(F"), keys(imp_correction))

            if is_v35
                sub_data["scaling_factor"] =
                    sort_values_by_key_prefix_v35(imp_correction, "Re(F")
                sub_data["scaling_factor_imag"] =
                    sort_values_by_key_prefix_v35(imp_correction, "Im(F")
                sub_data["tap_or_angle"] =
                    sort_values_by_key_prefix_v35(imp_correction, "T")
            else
                sub_data["scaling_factor"] = sort_values_by_key_prefix(imp_correction, "F")
                sub_data["tap_or_angle"] = sort_values_by_key_prefix(imp_correction, "T")
            end

            sub_data["source_id"] = ["impedance_correction", sub_data["table_number"]]
            sub_data["index"] = length(pm_data["impedance_correction"]) + 1

            if import_all
                _import_remaining_keys!(sub_data, imp_correction)
            end

            push!(pm_data["impedance_correction"], sub_data)
        end
    end
    return
end

"""
Builds the clean node Dict for one substation NODE record. `vm`/`va` are carried
only when the RAW stored a solved voltage for the node; when omitted the keys are
left absent so the node inherits its bus voltage downstream, rather than being
defaulted to a flat 1.0/0.0 that would masquerade as a genuine solution.
"""
function _psse2pm_substation_node(node::Dict)
    clean = Dict{String, Any}(
        "number" => node["NI"],
        "name" => node["NAME"],
        "bus" => node["I"],
        "status" => node["STATUS"],
    )
    get(node, "VM", "") isa Number && (clean["vm"] = node["VM"])
    get(node, "VA", "") isa Number && (clean["va"] = node["VA"])
    return clean
end

function _psse2pm_substation_data!(pm_data::Dict, pti_data::Dict, import_all::Bool)
    @info "Parsing PSS(R)E Substation data into a PowerModels Dict..."
    pm_data["substation"] = []

    if !haskey(pti_data, "SUBSTATION DATA")
        return
    end

    # A substation declaring no nodes attaches to no bus, so it has nothing to contribute to
    # the bus-branch model; the record stays in `pti_data`.
    nodeless_count = 0
    for substation in pti_data["SUBSTATION DATA"]
        if isempty(substation["NODES"])
            nodeless_count += 1
            n_devices = length(substation["SWITCHING DEVICES"])
            n_terminals = length(substation["TERMINALS"])
            if n_devices + n_terminals > 0
                @warn "Substation $(substation["IS"]) declares no nodes but has $n_devices switching device(s) and $n_terminals terminal(s); dropping it."
            end
            continue
        end

        sub_data = Dict{String, Any}()
        sub_data["number"] = pop!(substation, "IS")
        sub_data["name"] = pop!(substation, "NAME")
        sub_data["latitude"] = pop!(substation, "LATITUDE")
        sub_data["longitude"] = pop!(substation, "LONGITUDE")
        sub_data["grounding_resistance"] = pop!(substation, "SGR")

        sub_data["nodes"] =
            [_psse2pm_substation_node(node) for node in pop!(substation, "NODES")]

        sub_data["switching_devices"] = [
            Dict{String, Any}(
                "from_node" => device["NI"],
                "to_node" => device["NJ"],
                "ckt" => device["CKT"],
                "name" => device["NAME"],
                "device_type" => device["TYPE"],
                "status" => device["STATUS"],
                "normal_status" => device["NSTAT"],
                "x" => device["X"],
                "rates" => [device["RATE1"], device["RATE2"], device["RATE3"]],
            ) for device in pop!(substation, "SWITCHING DEVICES")
        ]

        sub_data["terminals"] = [
            Dict{String, Any}(
                "bus" => terminal["I"],
                "node" => terminal["NI"],
                "type" => terminal["TYP"],
                "id" => terminal["ID"],
                "secondary_bus" => terminal["J"],
                "tertiary_bus" => terminal["K"],
            ) for terminal in pop!(substation, "TERMINALS")
        ]

        sub_data["source_id"] = ["substation", sub_data["number"]]
        sub_data["index"] = length(pm_data["substation"]) + 1

        if import_all
            _import_remaining_keys!(sub_data, substation)
        end

        push!(pm_data["substation"], sub_data)
    end

    if nodeless_count > 0
        @info "Dropped $nodeless_count PSS(R)E substation(s) that declare no nodes and so attach to no bus."
    end
    return
end

function _psse2pm_storage!(pm_data::Dict, pti_data::Dict, import_all::Bool)
    @warn "This PSS(R)E parser currently doesn't support Storage data parsing..."
    pm_data["storage"] = []
    return
end

"""
    _pti_to_powermodels!(pti_data)

Converts PSS(R)E-style data parsed from a PTI raw file, passed by `pti_data`
into a format suitable for use internally in PowerModels. Imports all remaining
data from the PTI file if `import_all` is true (Default: false). Set `solved_case` when the
file was written out after a converged power flow, so that every switched shunt's BINIT is
taken as its solved admittance (see `_binit_is_authoritative`).
"""
function _pti_to_powermodels!(
    pti_data::Dict;
    import_all = false,
    validate = true,
    correct_branch_rating = true,
    solved_case = false,
)::Dict
    pm_data = Dict{String, Any}()

    rev = pop!(pti_data["CASE IDENTIFICATION"][1], "REV")

    pm_data["per_unit"] = false
    pm_data["source_type"] = "pti"
    pm_data["source_version"] = "$rev"
    pm_data["baseMVA"] =
        _checked_base_mva(pop!(pti_data["CASE IDENTIFICATION"][1], "SBASE"))
    pm_data["base_frequency"] = pop!(pti_data["CASE IDENTIFICATION"][1], "BASFRQ")
    pm_data["name"] = pop!(pti_data["CASE IDENTIFICATION"][1], "NAME")
    if haskey(pti_data, "SYSTEM-WIDE DATA")
        pm_data["solver_settings"] = only(pop!(pti_data, "SYSTEM-WIDE DATA"))
    end

    if import_all
        _import_remaining_keys!(pm_data, pti_data["CASE IDENTIFICATION"][1])
    end

    _psse2pm_interarea_transfer!(pm_data, pti_data, import_all)
    _psse2pm_area_interchange!(pm_data, pti_data, import_all)
    _psse2pm_zone!(pm_data, pti_data, import_all)
    _psse2pm_owner!(pm_data, pti_data, import_all)
    # Order matters here. Buses need to parsed first
    _psse2pm_bus!(pm_data, pti_data, import_all)
    # The substation section is read next so its node-buses exist in pm_data["bus"]
    # before any device section is parsed; every device is then created with the
    # node-bus endpoints its TERMINAL records assign, and the isolated-bus policy each
    # section already applies sees the final topology natively.
    _psse2pm_substation_data!(pm_data, pti_data, import_all)
    nb = _prepare_node_breaker!(pm_data)
    # Branches need to be parsed after buses to find topologically connected buses
    _psse2pm_branch!(pm_data, pti_data, import_all, nb)
    _psse2pm_switch_breaker!(pm_data, pti_data, import_all, nb)
    # Runs after the switch/breaker/other sections exist, so their initialization
    # cannot wipe the substation switching devices appended here.
    _create_node_breaker_switch_entries!(pm_data, nb)
    _psse2pm_multisection_line!(pm_data, pti_data, import_all)
    _psse2pm_transformer!(pm_data, pti_data, import_all, nb)
    # Injectors need to be parsed after branches and transformers to find topologically connected buses
    _psse2pm_load!(pm_data, pti_data, import_all, nb)
    _psse2pm_shunt!(pm_data, pti_data, import_all, nb, solved_case)
    _psse2pm_generator!(pm_data, pti_data, import_all, nb)
    _migrate_node_breaker_gen_bus_type!(pm_data, nb)
    _psse2pm_facts!(pm_data, pti_data, import_all, nb)

    _psse2pm_dcline!(pm_data, pti_data, import_all, nb)
    _warn_unmatched_terminals(nb)
    _psse2pm_impedance_correction!(pm_data, pti_data, import_all)
    _psse2pm_storage!(pm_data, pti_data, import_all)

    if pm_data["has_isolated_type_buses"]
        bus_numbers = Set(v["bus_i"] for (_, v) in pm_data["bus"])
        topologically_isolated_buses = setdiff(bus_numbers, pm_data["connected_buses"])
        convert_to_pq =
            setdiff(
                pm_data["candidate_isolated_to_pq_buses"],
                pm_data["candidate_isolated_to_pv_buses"],
            )
        convert_to_pv = pm_data["candidate_isolated_to_pv_buses"]

        for b in setdiff!(convert_to_pq, topologically_isolated_buses)
            pm_data["bus"][b]["bus_type"] = PM_BUS_TYPE_PQ
        end
        for b in setdiff!(convert_to_pv, topologically_isolated_buses)
            pm_data["bus"][b]["bus_type"] = PM_BUS_TYPE_PV
        end

        if !isempty(topologically_isolated_buses)
            for b in topologically_isolated_buses
                if pm_data["bus"][b]["bus_type"] == PM_BUS_TYPE_ISOLATED
                    continue
                else
                    b_number = pm_data["bus"][b]["bus_i"]
                    b_type = pm_data["bus"][b]["bus_type"]
                    if b_type == PM_BUS_TYPE_REF
                        error(
                            "PSEE reference bus $(b_number) that is topologically isolated from the system. Indicates an error in the data.",
                        )
                    end
                    @error "PSEE data file contains a topologically isolated bus $(b_number) that is disconnected from the system and set to bus_type = $(b_type) instead of 4. Likely indicates an error in the data."
                    pm_data["bus"][b]["bus_type"] = PM_BUS_TYPE_ISOLATED
                    pm_data["bus"][b]["bus_status"] = false
                end
            end
        end
    end

    _psse2pm_area_slack!(pm_data)

    if import_all
        _import_remaining_comps!(
            pm_data,
            pti_data;
            exclude = [
                "CASE IDENTIFICATION",
                "BUS",
                "LOAD",
                "FIXED SHUNT",
                "SWITCHED SHUNT",
                "GENERATOR",
                "BRANCH",
                "TRANSFORMER",
                "TWO-TERMINAL DC",
                "VOLTAGE SOURCE CONVERTER",
                "AREA INTERCHANGE",
                "INTER-AREA TRANSFER",
                "ZONE",
                "SWITCHING DEVICE",
                "MULTI-SECTION LINE",
                "IMPEDANCE CORRECTION",
                "SUBSTATION DATA",
                "FACTS CONTROL DEVICE",
                "OWNER",
                "SWITCHES_AS_BRANCHES",
            ],
        )
    end

    # update lookup structure
    for (k, v) in pm_data
        if isa(v, Array)
            dict = Dict{String, Any}()
            for item in v
                @assert("index" in keys(item))
                dict[string(item["index"])] = item
            end
            pm_data[k] = dict
        end
    end

    if validate
        correct_network_data!(pm_data; correct_branch_rating = correct_branch_rating)
    end

    return pm_data
end

"""
    parse_psse(filename::String; kwargs...)::Dict

Parses directly from file
"""
function parse_psse(filename::String; kwargs...)::Dict
    pm_data = open(filename) do f
        parse_psse(f; kwargs...)
    end

    return pm_data
end

"""
    function parse_psse(io::IO; kwargs...)::Dict

Parses directly from iostream
"""
function parse_psse(io::IO; kwargs...)::Dict
    @info(
        "The PSS(R)E parser currently supports buses, loads, shunts, generators, branches, switches, breakers, IC tables, transformers, facts, and dc lines",
    )
    pti_data = parse_pti(io)
    pm = _pti_to_powermodels!(pti_data; kwargs...)
    return pm
end
