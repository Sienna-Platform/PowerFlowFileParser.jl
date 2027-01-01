const DYNAMICS_DYR_DIR = joinpath(DATA_DIR, "psse_dyr")
const DYNAMICS_ACTIVSG2000_RAW = joinpath(DATA_DIR, "ACTIVSg2000", "ACTIVSg2000.RAW")

dynamics_system(raw::AbstractString, dyr::AbstractString) = PFP.build_openapi_system(
    joinpath(PSSE_RAW_DIR, raw),
    joinpath(DYNAMICS_DYR_DIR, dyr),
)

const DYNAMIC_INJECTION_TYPES =
    ("DynamicGenerator", "DynamicInverter", "AggregateDistributedGenerationA")

dynamic_injections(sys) =
    [c for t in DYNAMIC_INJECTION_TYPES for c in PFP.get_components(sys, t)]

all_rows(sys) = [
    row for type_name in PFP.component_type_names(sys) for
    row in PFP.get_components(sys, type_name)
]

has_injector(::Int) = true
has_injector(::Any) = false

named(sys, type_name, name) =
    only(c for c in PFP.get_components(sys, type_name) if PFP.get_value(c, :name) == name)

"""Check the link rules of SiennaSchemas `dynamic_links.py` that need no schema tree: unique
ids, `dynamic_injector` naming an injection of the same name, and every function block
named by exactly one injection (through the injection, or through a machine's `base_machine`)."""
function dynamic_link_problems(sys)
    problems = String[]
    ids = [PFP.get_value(row, :id) for row in all_rows(sys)]
    allunique(ids) || push!(problems, "component ids are not unique")
    injections = Dict(PFP.get_value(i, :id) => i for i in dynamic_injections(sys))
    blocks = Dict{Int, String}()
    for row in all_rows(sys)
        type_name = string(nameof(typeof(row)))
        if parentmodule(typeof(row)) === PFP.PD && !(type_name in DYNAMIC_INJECTION_TYPES)
            blocks[PFP.get_value(row, :id)] = type_name
        end
    end
    named_by = Dict{Int, Int}()
    for (id, injection) in injections
        for field in (
            :synchronous_machine_dynamics, :shaft, :excitation_system_dynamics,
            :turbine_governor_dynamics, :power_system_stabilizer_dynamics, :converter,
            :active_power_control, :reactive_power_control, :inner_control, :dc_source,
            :reference_frame_rotation, :filter,
        )
            if hasfield(typeof(injection), field)
                block = PFP.get_value(injection, field)
                named_by[block] = get(named_by, block, 0) + 1
            end
        end
    end
    for type_name in
        ("RoundRotorQuadratic", "RoundRotorExponential", "SalientPoleQuadratic")
        for machine in PFP.get_components(sys, type_name)
            base = PFP.get_value(machine, :base_machine)
            named_by[base] = get(named_by, base, 0) + 1
        end
    end
    for id in keys(blocks)
        if get(named_by, id, 0) != 1 && !haskey(injections, id)
            push!(problems, "block $id ($(blocks[id])) named $(get(named_by, id, 0)) times")
        end
    end
    owners = Dict{Int, String}()
    for type_name in ("ThermalStandard", "SynchronousCondenser")
        for device in PFP.get_components(sys, type_name)
            target = PFP.get_value(device, :dynamic_injector)
            if has_injector(target)
                if !haskey(injections, target)
                    push!(problems, "$(PFP.get_value(device, :name)) names $target")
                elseif PFP.get_value(injections[target], :name) !=
                       PFP.get_value(device, :name)
                    push!(problems, "name mismatch for injection $target")
                elseif haskey(owners, target)
                    push!(problems, "injection $target named twice")
                end
                owners[target] = PFP.get_value(device, :name)
            end
        end
    end
    for id in keys(injections)
        haskey(owners, id) || push!(problems, "injection $id has no static device")
    end
    return problems
end

@testset "dynamics: 2-area, 11-bus, 4-generator benchmark" begin
    sys = dynamics_system("Benchmark_4ger_33_2015.RAW", "Benchmark_4ger_33_2015.dyr")
    injections = dynamic_injections(sys)
    @test length(injections) == 4
    @test isempty(dynamic_link_problems(sys))
    @test length(PFP.get_components(sys, "RoundRotorExponential")) == 4
    @test isempty(PFP.get_components(sys, "Source"))
    for injection in injections
        @test PFP.get_value(injection, :frequency_ref) == 60.0
        @test PFP.get_value(injection, :base_power) == 900.0
    end
end

@testset "dynamics: benchmark with renewables" begin
    sys = dynamics_system(
        "Benchmark_4ger_33_2015_RENA.RAW",
        "Benchmark_4ger_33_2015_RENA.dyr",
    )
    @test length(dynamic_injections(sys)) == 5
    @test isempty(dynamic_link_problems(sys))
    inverter = only(PFP.get_components(sys, "DynamicInverter"))
    @test PFP.get_value(inverter, :current_limitation) === nothing
    @test PFP.get_value(inverter, :frequency_ref) == 60.0
    plls = PFP.get_components(sys, "FixedFrequency")
    @test PFP.get_value(only(plls), :frequency) == 60.0
    for type_name in ("ActiveRenewableControllerAB", "ReactiveRenewableControllerAB")
        control = only(PFP.get_components(sys, type_name))
        @test PFP.get_value(control, :branch_id_control) == "0"
        @test PFP.get_value(control, :plant_flag)
    end
    @test only(PFP.get_components(sys, "RECurrentControlB")).id ==
          PFP.get_value(inverter, :inner_control)
    @test only(PFP.get_components(sys, "FixedDCSource")).voltage == 750.0
end

@testset "dynamics: new models of a dyr file" begin
    # A generator with ESST3A and PSS2B, REEC_D without a plant control, and REGFM_B1.
    text = """
    101 'GENCLS' 1 3.1 2.0 /
    101 'ESST3A' 1 0.02 0.2 -0.2 8.0 1.0 5.0 20.0 0.0 99.0 -99.0 1.0 3.67 0.435 5.48 0.01
        0.0098 3.86 3.33 0.4 99.0 0.0 /
    101 'PSS2B' 1 1 0 3 0 5 1 2.0 2.0 0.0 2.0 0.0 2.0 0.2 1.0 0.5 0.1 10.0 0.25 0.04 0.2 0.03
        0.0 0.0 1.0 -1.0 1.0 -1.0 0.1 -0.1 /
    102 'REGCA1' 1 0 0.02 10.0 0.9 0.4 1.22 1.2 0.8 0.4 -1.3 0.02 0.7 99.0 -99.0 1.0 /
    102 'USRMDL' 1 'REECDU1' 102 0 6 77 7 20 0 0 0 0 1 0
        -99 99 0.02 -0.05 0.05 0 1 -1 0 0 0 0 0.02 1 -1 1.1 0.9 0 0 1 1 0 0.02 99 -99 1 -1 1.2 0.02
        0.5 0.4 1.0 1.2 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0
        $(join(zeros(20), " ")) 0 0 0.02 0 1 -1 2 0 /
    103 'USRMDL' 1 'REGFMB1U' 101 1 6 25 14 17 0 0 1 1 1 1 0.05 0 5.0 0.02 0.05 -0.05 0.265
        2.65 0.2 -0.2 0 0.5 0 100 50 1.0 0.9 2.0 1.5 0.02 0.02 0 0 1.0 0.05 /
    """
    pm = PFP.PowerModelsData(joinpath(PSSE_RAW_DIR, "ThreeBusNetwork.raw"))
    unit = only(g for g in values(pm.data["gen"]) if g["gen_bus"] == 103)
    unit["r_source"], unit["x_source"] = 0.01, 0.15
    sys = PFP.build_openapi_system(pm, PFP.assemble_dyr(PFP.parse_dyr_text(text)))
    @test isempty(dynamic_link_problems(sys))
    block(type_name) = only(PFP.get_components(sys, type_name))
    @test PFP.get_value(block("ESST3A"), :vg_max) == 3.86
    @test PFP.get_value(block("PSS2B"), :vst_lim) == [-0.1, 0.1]
    @test !PFP.get_value(block("ActiveRenewableControllerAD"), :plant_flag)
    inner = block("RECurrentControlD")
    @test [(p.x, p.y) for p in PFP.get_value(inner, :vdl_q)] == [(0.5, 0.4), (1.0, 1.2)]
    @test isempty(PFP.get_value(inner, :vdl_p))
    # The impedance of the unit is in the RAW file.
    unit = only(
        d for d in PFP.get_components(sys, "DynamicInverter") if
        PFP.get_value(d, :name) == "generator-103-1"
    )
    filters = PFP.get_components(sys, "RLFilter")
    impedances =
        Dict(
            PFP.get_value(f, :id) => (PFP.get_value(f, :rf), PFP.get_value(f, :lf)) for
            f in filters
        )
    @test impedances[PFP.get_value(unit, :filter)] == (0.01, 0.15)
    @test count(==((0.0, 0.0)), values(impedances)) == 1
    for (class, type_name) in (
        :converter => "GridFormingConverter",
        :active_power_control => "ActiveGridFormingControllerB",
        :reactive_power_control => "ReactiveGridFormingControllerB",
        :inner_control => "GridFormingVoltageControllerB",
        :reference_frame_rotation => "LimitedPLL",
    )
        @test PFP.get_value(unit, class) == PFP.get_value(block(type_name), :id)
    end
    mktempdir() do dir
        file = joinpath(dir, "system.json")
        PFP.to_json(sys, file)
        @test occursin("VDL_q", read(file, String))
    end
end

@testset "dynamics: REGFM_A1 and a battery with REEC_C" begin
    text = """
    101 'GENCLS' 1 3.1 2.0 /
    102 'REGCA1' 1 0 0.02 10.0 0.9 0.4 1.22 1.2 0.8 0.4 -1.3 0.02 0.7 99.0 -99.0 1.0 /
    102 'REECC1' 1 0 0 0 1 0 -99 99 0.02 -0.05 0.05 0 1 -1 0 0.02 1 -1 1.1 0.9 0 0 1 1 0.02
        99 -99 1 -1 1.2 0.02 0.5 0.4 1.0 1.2 0 0 0 0 0 0 0 0 0 0 0 0 9999 0.5 0.8 0.2 /
    103 'REGFMA1' 1 1 1 0.01 0.01 0.01 2.0 1.15 0.0 0.9 0.0 0.44 -0.44 0.01 0.05 0.01 0.1
        3.0 20.0 0.0 5.86 /
    """
    pm = PFP.PowerModelsData(joinpath(PSSE_RAW_DIR, "ThreeBusNetwork.raw"))
    unit = only(g for g in values(pm.data["gen"]) if g["gen_bus"] == 103)
    unit["r_source"], unit["x_source"] = 0.0, 0.15
    sys = PFP.build_openapi_system(pm, PFP.assemble_dyr(PFP.parse_dyr_text(text)))
    @test isempty(dynamic_link_problems(sys))
    block(type_name) = only(PFP.get_components(sys, type_name))
    @test PFP.get_value(block("RECurrentControlD"), :ke) == 1.0
    @test !PFP.get_value(block("ActiveRenewableControllerAD"), :plant_flag)
    inverter = named(sys, "DynamicInverter", "generator-103-1")
    for (class, type_name) in (
        :converter => "GridFormingConverter",
        :active_power_control => "ActiveGridFormingControllerA",
        :reactive_power_control => "ReactiveGridFormingControllerA",
        :inner_control => "GridFormingVoltageControllerA",
    )
        @test PFP.get_value(inverter, class) == PFP.get_value(block(type_name), :id)
    end
    filter_id = PFP.get_value(inverter, :filter)
    unit_filter = only(
        f for
        f in PFP.get_components(sys, "RLFilter") if PFP.get_value(f, :id) == filter_id
    )
    @test PFP.get_value(unit_filter, :lf) == 0.15
end

@testset "dynamics: new machine, exciter and governor models of a dyr file" begin
    text = """
    101 'GENTPJ1' 1 6.7 0.04 0.0 0.08 3.0 0.0 2.1 2.0 0.26 2.0 0.2 0.2 0.15 0.05 0.4 0.1 /
    101 'AC7B' 1 0.01 20 10 0 0 100 -100 5 1 20 -20 0 10 0 1 0 1 0.15 0.6 1 0.8 15 0 3 0.05 4 0.2 /
    101 'HYG3' 1 1 0.05 0 0 0.05 1.5 0.3 0.5 0.1 2 0.05 0.15 -0.15 1 0 0
        0.1 0 0.5 0.6 0.9 0.95 0 0 0 0 0 0 1 0.08 1.3 1.2 0 110 0.0003 0 -0.0003 /
    101 'IEEEVC' 1 0.01 0.05 /
    102 'GENCLS' 1 3.1 2.0 /
    103 'GENCLS' 1 3.1 2.0 /
    """
    pm = PFP.PowerModelsData(joinpath(PSSE_RAW_DIR, "ThreeBusNetwork.raw"))
    unit = only(g for g in values(pm.data["gen"]) if g["gen_bus"] == 101)
    unit["r_source"] = 0.01
    sys = PFP.build_openapi_system(pm, PFP.assemble_dyr(PFP.parse_dyr_text(text)))
    @test isempty(dynamic_link_problems(sys))
    block(type_name) = only(PFP.get_components(sys, type_name))
    # The resistance of the machine is in the RAW file.
    @test PFP.get_value(block("GENTPJ"), :r) == 0.01
    @test PFP.get_value(block("ESAC7C"), :vfe_max) == 15.0
    curve = PFP.get_value(block("HYG3"), :gate_curve)
    @test [(p.x, p.y) for p in curve] == [(0.1, 0.0), (0.5, 0.6), (0.9, 0.95)]
    @test PFP.get_value(block("HYG3"), :t_rate) == 110.0
    generator = named(sys, "DynamicGenerator", "generator-101-1")
    @test PFP.get_value(generator, :r_comp) == -0.01
    @test PFP.get_value(generator, :x_comp) == -0.05
end

@testset "dynamics: 240 bus WECC" begin
    sys = dynamics_system("240busWECC_2018_PSS33.raw", "240busWECC_2018_PSS.dyr")
    @test length(dynamic_injections(sys)) == 146
    @test length(PFP.get_components(sys, "DynamicGenerator")) == 109
    @test length(PFP.get_components(sys, "DynamicInverter")) == 37
    @test isempty(dynamic_link_problems(sys))
end

@testset "dynamics: 2000 bus" begin
    sys = PFP.build_openapi_system(
        DYNAMICS_ACTIVSG2000_RAW,
        joinpath(DYNAMICS_DYR_DIR, "ACTIVSg2000_dynamics.dyr"),
    )
    @test length(dynamic_injections(sys)) == 435
    @test isempty(dynamic_link_problems(sys))
    statics = [
        PFP.get_components(sys, "ThermalStandard")
        PFP.get_components(sys, "SynchronousCondenser")
    ]
    @test all(typeof(PFP.get_value(g, :dynamic_injector)) == Int for g in statics)
end

@testset "dynamics: GENROE values, SEXS values, GENCLS and Source fallbacks" begin
    gencls = dynamics_system("ThreeBusNetwork.raw", "TestGENCLS.dyr")
    @test isempty(dynamic_link_problems(gencls))

    # Bus 102 has H = 0, so a voltage source replaces the machine.
    @test isempty(
        [
        g for g in PFP.get_components(gencls, "ThermalStandard") if
        PFP.get_value(g, :name) == "generator-102-1"
    ],
    )
    source = named(gencls, "Source", "generator-102-1")
    @test PFP.get_value(source, :x_th) > 0.0

    genroe = named(gencls, "ThermalStandard", "generator-101-1")
    injection = only(
        i for i in PFP.get_components(gencls, "DynamicGenerator") if
        PFP.get_value(i, :id) == PFP.get_value(genroe, :dynamic_injector)
    )
    machine = only(PFP.get_components(gencls, "RoundRotorMachine"))
    @test machine.td0_p == 8.0
    @test machine.xd_pp == 0.25
    @test machine.se == [0.0392, 0.2672]
    @test machine.r == PFP.get_ext(gencls, PFP.get_value(genroe, :id))["r"]
    shafts = Dict(s.id => s for s in PFP.get_components(gencls, "SingleMass"))
    @test shafts[PFP.get_value(injection, :shaft)].h == 6.5
    avr = only(PFP.get_components(gencls, "ESST1A"))
    @test avr.id == PFP.get_value(injection, :excitation_system_dynamics)

    # GENCLS: R and Xd_p come from RSORCE and XSORCE of the RAW generator.
    cls = named(gencls, "ThermalStandard", "generator-103-1")
    base_machine = only(PFP.get_components(gencls, "BaseMachine"))
    ext = PFP.get_ext(gencls, PFP.get_value(cls, :id))
    @test base_machine.r == ext["r"]
    @test base_machine.xd_p == ext["x"]
    @test all(a.vf == 1.0 for a in PFP.get_components(gencls, "AVRFixed"))
    @test all(g.efficiency == 1.0 for g in PFP.get_components(gencls, "TGFixed"))

    # No record for bus 102 at all: also a voltage source.
    nocls = dynamics_system("ThreeBusNetwork.raw", "Test-NoCLS.dyr")
    @test isempty(dynamic_link_problems(nocls))
    @test typeof(PFP.get_value(named(nocls, "Source", "generator-102-1"), :bus)) == Int

    sexs = dynamics_system("ThreeBusNetwork.raw", "test_SEXS.dyr")
    avr = only(PFP.get_components(sexs, "SEXS"))
    @test avr.ta_tb == 0.4
    @test avr.tb == 5.0
    @test avr.k == 20.0
    @test avr.te == 1.0
    @test avr.v_lim.min == -50.0
    @test avr.v_lim.max == 50.0
end

@testset "dynamics: needs the system frequency, DER takes the static base" begin
    pm = PFP.PowerModelsData(joinpath(PSSE_RAW_DIR, "Benchmark_4ger_33_2015.RAW"))
    @test pm.data["base_frequency"] == 60.0
    delete!(pm.data, "base_frequency")
    dyr = PFP.parse_dyr(joinpath(DYNAMICS_DYR_DIR, "Benchmark_4ger_33_2015.dyr"))
    @test_throws IS.DataFormatError PFP.build_openapi_system(pm, dyr)

    pm.data["base_frequency"] = 50.0
    sys = PFP.build_openapi_system(pm, dyr)
    @test PFP.PC.get_frequency(PFP.get_document(sys)) == 50.0
    @test all(PFP.get_value(i, :frequency_ref) == 50.0 for i in dynamic_injections(sys))

    pm = PFP.PowerModelsData(joinpath(PSSE_RAW_DIR, "Benchmark_4ger_33_2015_RENA.RAW"))
    pm.data["base_frequency"] = 50.0
    dyr = PFP.parse_dyr(joinpath(DYNAMICS_DYR_DIR, "Benchmark_4ger_33_2015_RENA.dyr"))
    estimator =
        only(PFP.get_components(PFP.build_openapi_system(pm, dyr), "FixedFrequency"))
    @test PFP.get_value(estimator, :frequency) == 50.0

    sys = dynamics_system("240_bus_new_2.raw", "240_bus_remap2_dera2.dyr")
    @test !isempty(PFP.get_components(sys, "AggregateDistributedGenerationA"))
    @test isempty(dynamic_link_problems(sys))
    for der in PFP.get_components(sys, "AggregateDistributedGenerationA")
        device = named(sys, "ThermalStandard", PFP.get_value(der, :name))
        @test PFP.get_value(device, :dynamic_injector) == PFP.get_value(der, :id)
        @test PFP.get_value(der, :base_power) == PFP.get_value(device, :base_power)
    end
end

@testset "ACBus.voltage_setpoint and remote_regulated_bus" begin
    pm = fourteen_bus_pm_data()
    sys = PFP.build_openapi_system(pm)
    bus(number) = only(
        b for b in PFP.get_components(sys, "ACBus") if PFP.get_value(b, :number) == number
    )
    # PV bus 110 and slack bus 101 hold the generator `vg`; PQ bus 111 has no regulation.
    @test PFP.get_value(bus(110), :voltage_setpoint) == 1.0
    @test PFP.get_value(bus(101), :voltage_setpoint) == 1.0
    @test PFP.get_value(bus(111), :voltage_setpoint) === nothing
    for gen in PFP.get_components(sys, "ThermalStandard")
        @test PFP.get_value(gen, :remote_regulated_bus) === nothing
    end

    # A generator regulating a remote bus holds that bus, and names it by id.
    for entry in values(pm.data["gen"])
        if entry["gen_bus"] == 110
            entry["regulated_bus_number"] = 104
            entry["vg"] = 1.02
        end
    end
    sys = PFP.build_openapi_system(pm)
    @test PFP.get_value(bus(104), :voltage_setpoint) == 1.02
    gen = named(sys, "ThermalStandard", "generator-110-1")
    @test PFP.get_value(gen, :remote_regulated_bus) == PFP.get_value(bus(104), :id)
end

@testset "out-of-service VSC lines set only buses with no in-service setpoint" begin
    vsc(index; available, f_bus = 104, t_bus = 105, ac_from = true, set_from = 1.0,
        ac_to = false, set_to = 1.0, reg_from = 0) = Dict{String, Any}(
        "index" => index, "available" => available, "f_bus" => f_bus, "t_bus" => t_bus,
        "ac_voltage_control_from" => ac_from, "ac_setpoint_from" => set_from,
        "ac_voltage_control_to" => ac_to, "ac_setpoint_to" => set_to,
        "regulated_bus_number_from" => reg_from,
    )
    function setpoints_and_vsc_warnings(data)
        logs, setpoints = Test.collect_test_logs(; min_level = Logging.Warn) do
            PFP._bus_voltage_setpoints(data)
        end
        warnings = [l for l in logs if occursin(r"VSC converter", string(l.message))]
        return setpoints, warnings
    end
    function switch_off_generators!(data, bus)
        for entry in values(data["gen"])
            if entry["gen_bus"] == bus
                entry["gen_status"] = 0
            end
        end
        return
    end

    baseline = PFP._bus_voltage_setpoints(fourteen_bus_pm_data().data)
    @test !haskey(baseline, 104)
    @test !haskey(baseline, 105)
    @test haskey(baseline, 110)
    @test baseline[110] != 1.07

    @testset "fills a bus no in-service device regulates" begin
        pm = fourteen_bus_pm_data()
        pm.data["vscline"] =
            Dict{String, Any}("1" => vsc(1; available = false, set_from = 1.01))
        @test PFP._bus_voltage_setpoints(pm.data)[104] == 1.01
    end

    @testset "never overrides an in-service generator" begin
        pm = fourteen_bus_pm_data()
        pm.data["vscline"] = Dict{String, Any}(
            "1" => vsc(1; available = false, f_bus = 110, set_from = 1.07),
        )
        setpoints, warnings = setpoints_and_vsc_warnings(pm.data)
        @test setpoints[110] == baseline[110]
        @test isempty(warnings)
    end

    @testset "never overrides an in-service VSC line, whatever the key order" begin
        for (off_key, on_key) in (("1", "2"), ("2", "1"))
            pm = fourteen_bus_pm_data()
            pm.data["vscline"] = Dict{String, Any}(
                off_key => vsc(1; available = false, set_from = 1.07),
                on_key => vsc(2; available = true, set_from = 1.02),
            )
            setpoints, warnings = setpoints_and_vsc_warnings(pm.data)
            @test setpoints[104] == 1.02
            @test isempty(warnings)
        end
    end

    @testset "out-of-service lines that disagree on an in-service bus do not warn" begin
        pm = fourteen_bus_pm_data()
        pm.data["vscline"] = Dict{String, Any}(
            "1" => vsc(1; available = false, f_bus = 110, set_from = 1.01),
            "2" => vsc(2; available = false, f_bus = 110, set_from = 1.03),
        )
        setpoints, warnings = setpoints_and_vsc_warnings(pm.data)
        @test setpoints[110] == baseline[110]
        @test isempty(warnings)
    end

    @testset "two out-of-service lines that disagree keep the first and warn" begin
        pm = fourteen_bus_pm_data()
        pm.data["vscline"] = Dict{String, Any}(
            "1" => vsc(1; available = false, set_from = 1.01),
            "2" => vsc(2; available = false, set_from = 1.03),
        )
        setpoints = @test_logs(
            (:warn, r"VSC converter \(from\) of VSC line 2 regulates bus 104"),
            match_mode = :any,
            PFP._bus_voltage_setpoints(pm.data),
        )
        @test setpoints[104] == 1.01
    end

    @testset "an out-of-service generator does not outrank the line" begin
        pm = fourteen_bus_pm_data()
        switch_off_generators!(pm.data, 110)
        pm.data["vscline"] = Dict{String, Any}(
            "1" => vsc(1; available = false, f_bus = 110, set_from = 1.07),
        )
        @test PFP._bus_voltage_setpoints(pm.data)[110] == 1.07
    end

    @testset "a missing regulated bus falls back to the own terminal" begin
        pm = fourteen_bus_pm_data()
        pm.data["vscline"] = Dict{String, Any}(
            "1" => vsc(1; available = false, set_from = 1.01, reg_from = 99998),
        )
        setpoints = PFP._bus_voltage_setpoints(pm.data)
        @test setpoints[104] == 1.01
        @test !haskey(setpoints, 99998)
    end

    @testset "a converter without AC voltage control sets nothing" begin
        pm = fourteen_bus_pm_data()
        pm.data["vscline"] = Dict{String, Any}(
            "1" => vsc(1; available = false, ac_from = false, set_from = 1.01),
        )
        @test !haskey(PFP._bus_voltage_setpoints(pm.data), 104)
    end

    @testset "a lone out-of-service generator sets nothing" begin
        pm = fourteen_bus_pm_data()
        switch_off_generators!(pm.data, 110)
        @test !haskey(PFP._bus_voltage_setpoints(pm.data), 110)
    end

    @testset "the to converter is handled like the from converter" begin
        pm = fourteen_bus_pm_data()
        pm.data["vscline"] = Dict{String, Any}(
            "1" =>
                vsc(1; available = false, ac_from = false, ac_to = true, set_to = 1.02),
        )
        setpoints = PFP._bus_voltage_setpoints(pm.data)
        @test setpoints[105] == 1.02
        @test !haskey(setpoints, 104)
    end
end

@testset "generators with machine control mode 2 or 3 set no voltage setpoint" begin
    pm = fourteen_bus_pm_data()
    gens = [e for e in values(pm.data["gen"]) if e["gen_bus"] == 110]
    @test !isempty(gens)
    for mode in (0, 1, 4)
        for e in gens
            e["m_control_mode"] = mode
            e["vg"] = 1.04
        end
        @test PFP._bus_voltage_setpoints(pm.data)[110] == 1.04
    end
    for mode in (2, 3)
        for e in gens
            e["m_control_mode"] = mode
        end
        @test !haskey(PFP._bus_voltage_setpoints(pm.data), 110)
    end

    # A regulating generator on the same bus still sets it.
    template = first(gens)
    other = deepcopy(template)
    other["m_control_mode"] = 1
    other["vg"] = 1.05
    pm.data["gen"]["999"] = other
    @test PFP._bus_voltage_setpoints(pm.data)[110] == 1.05
end

@testset "TransformerCircuit regulated_bus and orientation from CONT" begin
    sys = PFP.OpenAPISystem(100.0)
    reg = PFP.get_registry(sys)
    ids = Dict(n => PFP.register_bus!(reg, n, "b$n") for n in (1, 2, 3))
    function regulated(cont, objective)
        circuit = PFP.stage(PFP.PO.TransformerCircuit)
        PFP._set_transformer_regulated_bus!(circuit, reg, cont, objective, ids[1], ids[2])
        return PFP.get_value(circuit, :regulated_bus),
        PFP.get_value(circuit, :regulated_bus_orientation)
    end
    @test regulated(0, "VOLTAGE_DISABLED") == (nothing, "UNDEFINED")
    @test regulated(0, "FIXED") == (nothing, "UNDEFINED")
    @test regulated(3, "FIXED") == (nothing, "UNDEFINED")
    @test regulated(2, "VOLTAGE") == (ids[2], "UNDEFINED")
    @test regulated(-1, "VOLTAGE_DISABLED") == (ids[1], "UNDEFINED")
    @test regulated(3, "VOLTAGE") == (ids[3], "TO")
    @test regulated(-3, "VOLTAGE") == (ids[3], "FROM")
    @test_throws IS.DataFormatError regulated(9, "VOLTAGE")
end

@testset "Source operation cost is PowerSystems' default ImportExportCost" begin
    cost = PFP.make_source_cost().value
    for curves in (cost.import_offer_curves, cost.export_offer_curves)
        @test curves.variable_cost_type == "COST"
        curve = curves.value_curve.value
        @test curve.curve_type == "INCREMENTAL"
        @test curve.initial_input == 0.0
        data = curve.function_data.value
        @test data.function_type == "PIECEWISE_STEP"
        @test data.x_coords == [0.0, 0.0]
        @test data.y_coords == [0.0]
    end
    @test cost.energy_import_weekly_limit == 1.0e6
    @test cost.energy_export_weekly_limit == 1.0e6

    sys = dynamics_system("ThreeBusNetwork.raw", "TestGENCLS.dyr")
    source = named(sys, "Source", "generator-102-1")
    @test PFP.get_value(source, :operation_cost).value.energy_import_weekly_limit == 1.0e6
end

@testset "a Source at the type-3 bus carries no active power setpoint" begin
    for (swing_bus, expected_null) in ((102, true), (101, false))
        pm = PFP.PowerModelsData(joinpath(PSSE_RAW_DIR, "ThreeBusNetwork.raw"))
        for (number, bus) in pm.data["bus"]
            if number == swing_bus
                bus["bus_type"] = 3
            else
                bus["bus_type"] = 2
            end
        end
        dyr = PFP.parse_dyr(joinpath(DYNAMICS_DYR_DIR, "TestGENCLS.dyr"))
        sys = PFP.build_openapi_system(pm, dyr)
        source = named(sys, "Source", "generator-102-1")
        if expected_null
            @test isnothing(PFP.get_value(source, :active_power_setpoint))
        else
            machine = only(
                g for g in values(pm.data["gen"]) if PFP._get_pm_dict_name(g) ==
                "generator-102-1"
            )
            @test PFP.get_value(source, :active_power_setpoint) ≈
                  machine["pg"] * PFP.get_base_power(sys)
        end
    end
end
