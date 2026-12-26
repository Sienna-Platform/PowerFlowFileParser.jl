const PSSE_DYR_DIR = joinpath(DATA_DIR, "psse_dyr")

dyr_records(file) = PFP.parse_dyr(joinpath(PSSE_DYR_DIR, file))
dyr_all(records) = [rec for bus in values(records) for rec in values(bus)]
dyr_count(records, kind) = count(rec -> rec.kind == kind, dyr_all(records))
dyr_fields(rec, class) = PFP.get_component(rec, class).fields
dyr_type(rec, class) = PFP.get_component(rec, class).type

@testset "dyr reader" begin
    text = """
    // comment line
    101 'GENCLS' 1
        3.1, 2.0 /
    102 'GENCLS' '2' 0.0 0.0 /

    103 'GENCLS' 1 1.0 2.0 /
    """
    parsed = PFP.parse_dyr_text(text)
    @test sort(collect(keys(parsed))) == [101, 102, 103]
    @test parsed[101][("GENCLS", "1")] == [3.1, 2.0]
    @test parsed[102][("GENCLS", "2")] == [0.0, 0.0]

    @test_throws DataFormatError PFP.parse_dyr_text("101 'GENCLS' 1 3.1 2.0")
    @test_throws DataFormatError PFP.parse_dyr_text("101 'GENCLS' 1 3.1 abc /")
    @test_throws DataFormatError PFP.parse_dyr_text("101 'GENCLS' /")
    @test_throws DataFormatError PFP.parse_dyr_text(
        "101 'GENCLS' 1 1.0 /\n101 'GENCLS' 1 2.0 /",
    )
    @test_throws DataFormatError PFP.parse_dyr_file(
        joinpath(PSSE_RAW_DIR, "Benchmark_4ger_33_2015.RAW"),
    )

    raw = PFP.parse_dyr_file(joinpath(PSSE_DYR_DIR, "TestGENCLS.dyr"))
    @test length(raw[101][("GENROE", "1")]) == 14
    @test raw[101][("ESST1A", "1")][1] == 1.0
    @test raw[103][("GENCLS", "1")] == [3.1, 2.0]
end

@testset "dyr assembly: unsupported, incomplete and conflicting data" begin
    gencls = "101 'GENCLS' 1 3.1 2.0 /\n"
    @test_logs (:warn, r"FOO.*not supported") PFP.assemble_dyr(
        PFP.parse_dyr_text(gencls * "101 'FOO' 1 1.0 /"),
    )
    @test_throws DataFormatError PFP.assemble_dyr(
        PFP.parse_dyr_text("101 'EXAC1A' 1 1.0 /"),
    )
    # Exciter without a machine
    @test_throws DataFormatError PFP.assemble_dyr(
        PFP.parse_dyr_text("101 'SEXS' 1 0.4 5 20 1 -50 50 /"),
    )
    # Too few parameters for the mapping
    @test_throws DataFormatError PFP.assemble_dyr(
        PFP.parse_dyr_text("101 'GENCLS' 1 3.1 /"),
    )
    # A generator model and an inverter model share an id
    @test_throws DataFormatError PFP.assemble_dyr(
        PFP.parse_dyr_text(gencls * "101 'REGCA1' 1 " * join(fill("1.0", 15), " ") * " /"),
    )
    # REGCA1 alone: no active, reactive or inner control model
    @test_throws DataFormatError PFP.assemble_dyr(
        PFP.parse_dyr_text("101 'REGCA1' 1 " * join(fill("1.0", 15), " ") * " /"),
    )
end

@testset "dyr: 2-area, 11-bus, 4-generator benchmark" begin
    records = dyr_records("Benchmark_4ger_33_2015.dyr")
    @test length(dyr_all(records)) == 4
    for rec in dyr_all(records)
        @test rec.kind == :generator
        @test dyr_type(rec, "synchronous_machine_dynamics") == "RoundRotorExponential"
        @test dyr_type(rec, "base_machine") == "RoundRotorMachine"
        @test dyr_fields(rec, "synchronous_machine_dynamics")["base_machine"] ==
              PFP.DyrRef("base_machine")
        @test first.(rec.components) == [
            "base_machine",
            "synchronous_machine_dynamics",
            "shaft",
            "excitation_system_dynamics",
            "turbine_governor_dynamics",
            "power_system_stabilizer_dynamics",
        ]
    end
end

@testset "dyr: benchmark with renewables" begin
    records = dyr_records("Benchmark_4ger_33_2015_RENA.dyr")
    @test length(dyr_all(records)) == 5
    @test dyr_count(records, :generator) == 4
    @test dyr_count(records, :inverter) == 1
    for rec in dyr_all(records)
        if rec.kind == :inverter
            @test dyr_type(rec, "inner_control") == "RECurrentControlB"
            @test dyr_type(rec, "converter") == "RenewableEnergyConverterTypeA"
            @test dyr_type(rec, "active_power_control") == "ActiveRenewableControllerAB"
            @test dyr_type(rec, "reactive_power_control") == "ReactiveRenewableControllerAB"
            @test !PFP.has_component(rec, "current_limitation")
            # psy5 defaults for the models a .dyr file does not hold
            @test dyr_type(rec, "dc_source") == "FixedDCSource"
            @test dyr_fields(rec, "dc_source")["voltage"] == 750.0
            @test dyr_type(rec, "filter") == "RLFilter"
            @test typeof(dyr_fields(rec, "reference_frame_rotation")["frequency"]) ==
                  PFP.DyrSystemFrequency
            apc = dyr_fields(rec, "active_power_control")
            @test typeof(apc["Freq_Flag"]) == Bool
            @test typeof(apc["bus_control"]) == Int
            @test typeof(dyr_fields(rec, "reactive_power_control")["branch_id_control"]) ==
                  String
            @test haskey(apc, "P_lim_inner")  # from REECB1
            @test haskey(apc, "K_pg")  # from REPCA1
        else
            @test dyr_type(rec, "synchronous_machine_dynamics") == "RoundRotorExponential"
        end
    end
end

@testset "dyr: 240 bus WECC" begin
    records = dyr_records("240busWECC_2018_PSS.dyr")
    @test length(dyr_all(records)) == 146
    for rec in dyr_all(records)
        if rec.kind == :generator
            @test dyr_type(rec, "synchronous_machine_dynamics") == "RoundRotorQuadratic"
        else
            @test dyr_type(rec, "inner_control") == "RECurrentControlB"
        end
    end
end

@testset "dyr: DERA1" begin
    records = dyr_records("240_bus_remap2_dera2.dyr")
    ders = filter(rec -> rec.kind == :der, dyr_all(records))
    @test length(ders) == 3
    fields = dyr_fields(first(ders), "dynamic_injection")
    @test dyr_type(first(ders), "dynamic_injection") == "AggregateDistributedGenerationA"
    @test fields["Pf_Flag"] === true
    @test fields["PQ_Flag"] === false
    @test fields["fl"] == 56.5
    @test fields["fdbd_pnts"] == (fdbd1 = -0.0006, fdbd2 = 0.0006)
    @test fields["vl_pnts"] == [[0.16, 0.44], [0.16, 0.94]]
    @test !haskey(fields, "name")
    @test !haskey(fields, "base_power")
end

@testset "dyr: GENCLS and GENROE parameters" begin
    gencls = dyr_records("TestGENCLS.dyr")
    nocls = dyr_records("Test-NoCLS.dyr")
    sexs = dyr_records("test_SEXS.dyr")

    rec = gencls[101]["1"]
    machine = dyr_fields(rec, "base_machine")
    shaft = dyr_fields(rec, "shaft")
    @test dyr_type(rec, "synchronous_machine_dynamics") == "RoundRotorExponential"
    @test machine["R"] == 0.0  # RAW RSORCE replaces it in phase 2
    @test machine["Td0_p"] == 8.0
    @test machine["Td0_pp"] == 0.03
    @test machine["Tq0_p"] == 0.4
    @test machine["Tq0_pp"] == 0.05
    @test machine["Xd"] == 1.8
    @test machine["Xq"] == 1.7
    @test machine["Xd_p"] == 0.3
    @test machine["Xd_pp"] == 0.25
    @test machine["Xl"] == 0.2
    @test machine["Se"] == [0.0392, 0.2672]
    @test shaft["H"] == 6.5
    @test shaft["D"] == 0.0
    A, B = dyr_fields(rec, "synchronous_machine_dynamics")["saturation_coeffs"]
    @test B ≈ 0.0392 atol = 1e-9
    @test A ≈ log(0.2672 / 0.0392) / log(1.2)

    # GENCLS: BaseMachine with the psy5 placeholders for R, Xd_p and eq_p
    for records in (gencls, nocls)
        rec = records[103]["1"]
        @test dyr_type(rec, "synchronous_machine_dynamics") == "BaseMachine"
        @test !PFP.has_component(rec, "base_machine")
        @test dyr_fields(rec, "synchronous_machine_dynamics") ==
              Dict("R" => 0.0, "Xd_p" => 1.0e-5, "eq_p" => 1.0)
        @test dyr_fields(rec, "shaft") == Dict("H" => 3.1, "D" => 2.0)
    end
    @test dyr_fields(gencls[102]["1"], "shaft")["H"] == 0.0

    # Defaults for a missing exciter, governor and stabilizer
    rec = gencls[103]["1"]
    @test dyr_type(rec, "excitation_system_dynamics") == "AVRFixed"
    @test dyr_fields(rec, "excitation_system_dynamics") == Dict("Vf" => 1.0)
    @test dyr_fields(rec, "turbine_governor_dynamics") == Dict("efficiency" => 1.0)
    @test dyr_fields(rec, "power_system_stabilizer_dynamics") == Dict("V_pss" => 0.0)

    # ESST1A on GENROE
    @test dyr_type(gencls[101]["1"], "excitation_system_dynamics") == "ESST1A"

    # SEXS
    avr = dyr_fields(sexs[101]["1"], "excitation_system_dynamics")
    @test dyr_type(sexs[101]["1"], "excitation_system_dynamics") == "SEXS"
    @test avr["Ta_Tb"] == 0.4
    @test avr["Tb"] == 5.0
    @test avr["K"] == 20.0
    @test avr["Te"] == 1.0
    @test avr["V_lim"] == (min = -50.0, max = 50.0)
end

@testset "dyr: IEEEG1 parameters" begin
    ieeeg1(values) = PFP.parse_dyr_text(
        "101 'GENCLS' 1 3.1 2.0 /\n101 'IEEEG1' 1 " * join(values, " ") * " /",
    )
    # JBUS, M, then K to K8. All values differ, so a value in the wrong place cannot pass.
    parameters = [
        102, 7, 20.5, 0.21, 0.02, 0.23, 0.6, -0.7, 0.95, 0.05, 0.31,
        0.41, 0.11, 8.1, 0.42, 0.12, 0.45, 0.13, 0.14, 0.51, 0.04, 0.15,
    ]
    # The schema has no field for the second unit, 7 at bus 102, so a warning names it.
    rec =
        @test_logs (:warn, r"bus 101, model IEEEG1, id 1: .*unit 7 at bus 102") PFP.assemble_dyr(
            ieeeg1(parameters),
        )[101]["1"]
    @test dyr_type(rec, "turbine_governor_dynamics") == "IEEETurbineGov1"
    @test dyr_fields(rec, "turbine_governor_dynamics") == Dict{String, Any}(
        "K" => 20.5, "T1" => 0.21, "T2" => 0.02, "T3" => 0.23, "U0" => 0.6, "U_c" => -0.7,
        "valve_position_limits" => (min = 0.05, max = 0.95), "T4" => 0.31,
        "K1" => 0.41, "K2" => 0.11, "T5" => 8.1, "K3" => 0.42, "K4" => 0.12,
        "T6" => 0.45, "K5" => 0.13, "K6" => 0.14, "T7" => 0.51, "K7" => 0.04, "K8" => 0.15,
    )
    @test_logs PFP.assemble_dyr(ieeeg1([0; 0; parameters[3:end]]))

    # A record without JBUS and M is too short, and not a shifted governor.
    @test_throws DataFormatError PFP.assemble_dyr(ieeeg1(parameters[3:end]))

    # The public record of bus 2056
    rec = dyr_records("ACTIVSg2000_dynamics.dyr")[2056]["1"]
    governor = dyr_fields(rec, "turbine_governor_dynamics")
    @test governor["K"] == 20.0
    @test governor["valve_position_limits"] == (min = 0.0, max = 1.1911)
    @test [governor["K$i"] for i in 1:2:7] == [1.0, 0.3471, 0.3093, 0.0]
end

@testset "dyr: GGOV1 rate limits" begin
    # The public records end in Rup = 99 and Rdown = -99.
    governors = [
        dyr_fields(rec, "turbine_governor_dynamics") for
        rec in dyr_all(dyr_records("ACTIVSg2000_dynamics.dyr")) if
        dyr_type(rec, "turbine_governor_dynamics") == "GeneralGovModel"
    ]
    @test length(governors) == 367
    @test all(g["R_lim"] == (up = 99.0, down = -99.0) for g in governors)
end

@testset "dyr: 2000 bus" begin
    records = dyr_records("ACTIVSg2000_dynamics.dyr")
    @test length(dyr_all(records)) == 435
    @test dyr_count(records, :generator) == 435
end

@testset "dyr: every file parses" begin
    for file in readdir(PSSE_DYR_DIR)
        if endswith(file, ".dyr")
            @test !isempty(dyr_all(dyr_records(file)))
        end
    end
end
