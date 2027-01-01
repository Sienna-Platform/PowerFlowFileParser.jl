const PSSE_DYR_DIR = joinpath(DATA_DIR, "psse_dyr")

dyr_records(file) = PFP.parse_dyr(joinpath(PSSE_DYR_DIR, file))
dyr_all(records) = [rec for bus in values(records) for rec in values(bus)]
dyr_count(records, kind) = count(rec -> rec.kind == kind, dyr_all(records))
dyr_fields(rec, class) = PFP.get_component(rec, class).fields
dyr_type(rec, class) = PFP.get_component(rec, class).type
const OUTER_CONTROLS = ("active_power_control", "reactive_power_control")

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
            # The frequency of the case is in the RAW file.
            @test isempty(dyr_fields(rec, "reference_frame_rotation"))
            apc = dyr_fields(rec, "active_power_control")
            @test typeof(apc["Freq_Flag"]) == Bool
            @test typeof(apc["bus_control"]) == Int
            for class in OUTER_CONTROLS
                @test dyr_fields(rec, class)["branch_id_control"] == "0"
                @test dyr_fields(rec, class)["Plant_Flag"]
            end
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

@testset "dyr: every mapped field exists in its schema type" begin
    for ((_, type), fields) in PFP.DYR_BLOCK_FIELDS, name in fields
        @test PFP._dyr_property(PFP._dyr_type(type), name) isa Symbol
    end
end

@testset "dyr: saturation with one zero value" begin
    coefficients(Se) = PFP._dyr_saturation_coefficients((1.0, 1.2), Se, "test")
    # A zero value means no saturation, as in PSS/E
    @test coefficients((0.0, 0.0)) == coefficients((0.0, 1.0)) == [0.0, 0.0]
    A, B = coefficients((0.1, 0.4))
    @test [B * (x - A)^2 / x for x in (1.0, 1.2)] ≈ [0.1, 0.4]
end

# Values that all differ, so a value in the wrong place cannot pass
dyr_numbers(n) = [k + 0.5 for k in 1:n]
dyr_record(id, values) = PFP.assemble_dyr(
    PFP.parse_dyr_text("101 'GENCLS' 1 3.1 2.0 /\n101 $id $(join(values, " ")) /"),
)[101]["1"]

@testset "dyr: exciters ESST3A and EXAC1A" begin
    rec = dyr_record("'ESST3A' 1", dyr_numbers(21))
    @test dyr_type(rec, "excitation_system_dynamics") == "ESST3A"
    @test dyr_fields(rec, "excitation_system_dynamics") == Dict{String, Any}(
        "Tr" => 1.5, "Vi_lim" => (min = 3.5, max = 2.5), "Km" => 4.5, "Tc" => 5.5,
        "Tb" => 6.5, "Ka" => 7.5, "Ta" => 8.5, "Vr_lim" => (min = 10.5, max = 9.5),
        "Kg" => 11.5, "Kp" => 12.5, "Ki" => 13.5, "VB_max" => 14.5, "Kc" => 15.5,
        "Xl" => 16.5, "VG_max" => 17.5, "thetap" => 18.5, "Tm" => 19.5,
        "Vm_lim" => (min = 21.5, max = 20.5),
    )
    rec = dyr_record("'EXAC1A' 1", dyr_numbers(17))
    @test dyr_type(rec, "excitation_system_dynamics") == "EXAC1A"
    # The only pair of limits goes to both limiters.
    @test dyr_fields(rec, "excitation_system_dynamics") == Dict{String, Any}(
        "Tr" => 1.5, "Tb" => 2.5, "Tc" => 3.5, "Ka" => 4.5, "Ta" => 5.5,
        "Va_lim" => (min = 7.5, max = 6.5), "Vr_lim" => (min = 7.5, max = 6.5),
        "Te" => 8.5, "Kf" => 9.5, "Tf" => 10.5, "Kc" => 11.5, "Kd" => 12.5, "Ke" => 13.5,
        "E_sat" => [14.5, 16.5], "Se" => [15.5, 17.5],
    )
end

@testset "dyr: machines GENTPJ1 and GENQECU" begin
    machine(rec) = dyr_fields(rec, "synchronous_machine_dynamics")
    reactances = Dict{String, Any}(
        "R" => 0.0, "Td0_p" => 1.5, "Td0_pp" => 2.5, "Tq0_p" => 3.5, "Tq0_pp" => 4.5,
        "Xd" => 7.5, "Xq" => 8.5, "Xd_p" => 9.5, "Xq_p" => 10.5, "Xd_pp" => 11.5,
        "Xq_pp" => 12.5, "Xl" => 13.5, "Se" => [14.5, 15.5],
    )
    values = join(dyr_numbers(16), " ")
    for (record, type, own) in (
        ("'GENTPJ1' 1 $values", "GENTPJ", Dict("Kis" => 16.5)),
        (
            "'USRMDL' 1 'GENQECU' 1 1 1 16 6 1 0 $values",
            "GENQEC",
            Dict("Kw" => 16.5, "sat_flag" => 0),
        ),
    )
        rec = PFP.assemble_dyr(PFP.parse_dyr_text("101 $record /"))[101]["1"]
        @test dyr_type(rec, "synchronous_machine_dynamics") == type
        @test machine(rec) == merge(reactances, own)
        @test dyr_fields(rec, "shaft") == Dict{String, Any}("H" => 5.5, "D" => 6.5)
    end
end

@testset "dyr: exciters AC7B, AC7C, ST4C, REXSYS and REXSY1" begin
    exciter(id, values) = dyr_fields(dyr_record(id, values), "excitation_system_dynamics")
    rotating = Dict{String, Any}(
        "Tr" => 1.5, "K_pr" => 2.5, "K_ir" => 3.5, "K_dr" => 4.5, "T_dr" => 5.5,
        "Vr_lim" => (min = 7.5, max = 6.5), "K_pa" => 8.5, "K_ia" => 9.5,
        "Va_lim" => (min = 11.5, max = 10.5), "Kp" => 12.5, "Kl" => 13.5,
        "K_f1" => 14.5, "K_f2" => 15.5, "K_f3" => 16.5, "T_f3" => 17.5, "Kc" => 18.5,
        "Kd" => 19.5, "Ke" => 20.5, "Te" => 21.5, "VFE_max" => 22.5, "VE_min" => 23.5,
        "E_sat" => [24.5, 26.5], "Se" => [25.5, 27.5],
    )
    neutral = Dict{String, Any}(
        "SW1_Flag" => 1, "SW2_Flag" => 1, "Ki" => 0.0, "Xl" => 0.0, "thetap" => 0.0,
        "Kc1" => 0.0, "VB_max" => 0.0, "Kr" => 0.0,
    )
    source = Dict{String, Any}(
        "SW1_Flag" => 2, "SW2_Flag" => 1, "Ki" => 28.5, "Xl" => 29.5, "thetap" => 30.5,
        "Kc1" => 31.5, "VB_max" => 32.5, "Kr" => 33.5,
    )
    @test exciter("'AC7B' 1", dyr_numbers(27)) == merge(rotating, neutral)
    @test exciter("'AC7C' 1", [1; 1; 1; 1; 2; 1; dyr_numbers(33)]) ==
          merge(rotating, source)
    @test exciter("'ST4C' 1", [1; 1; 1; 1; 2; dyr_numbers(21)]) == Dict{String, Any}(
        "SW1_Flag" => 2, "Tr" => 1.5, "K_pr" => 2.5, "K_ir" => 3.5,
        "Vr_lim" => (min = 5.5, max = 4.5), "K_pm" => 6.5, "K_im" => 7.5,
        "Vm_lim" => (min = 9.5, max = 8.5), "Ta" => 10.5,
        "Va_lim" => (min = 12.5, max = 11.5), "Kg" => 13.5, "Tg" => 14.5, "VG_max" => 15.5,
        "Kp" => 16.5, "Ki" => 17.5, "Xl" => 18.5, "thetap" => 19.5, "Kc" => 20.5,
        "VB_max" => 21.5,
    )
    numbers = dyr_numbers(33)
    numbers[16] = 2
    regulators = Dict{String, Any}(
        "Tr" => 1.5, "K_vp" => 2.5, "K_vi" => 3.5, "Vi_max" => 4.5, "Ta" => 5.5,
        "Tb1" => 6.5, "Tc1" => 7.5, "Tb2" => 8.5, "Tc2" => 9.5,
        "Vr_lim" => (min = 11.5, max = 10.5), "Kf" => 12.5, "Tf" => 13.5,
        "T_f1" => 14.5,
        "T_f2" => 15.5, "feedback_flag" => 2, "K_ip" => 17.5, "K_ii" => 18.5,
        "Tp" => 19.5,
        "Vf_lim" => (min = 21.5, max = 20.5), "Kh" => 22.5, "Ke" => 23.5, "Te" => 24.5,
        "Kc" => 25.5, "Kd" => 26.5, "E_sat" => [27.5, 29.5], "Se" => [28.5, 30.5],
        "F_1imf" => 31.5, "limit_flag" => 1, "Xc" => 0.0, "VC_max" => 0.0,
    )
    @test exciter("'REXSYS' 1", numbers[1:31]) == regulators
    @test exciter("'REXSY1' 1", numbers) ==
          merge(regulators, Dict("Xc" => 32.5, "VC_max" => 33.5))
end

@testset "dyr: hydro governors HYG3 and HYGOVR1" begin
    governor(rec) = dyr_fields(rec, "turbine_governor_dynamics")
    values = dyr_numbers(36)
    values[[15, 35]] .= 0.0
    values[36] = -values[34]
    values[24:27] .= 0.0
    rec = @test_logs dyr_record("'HYG3' 1 1", values)
    @test dyr_type(rec, "turbine_governor_dynamics") == "HYG3"
    @test governor(rec) == Dict{String, Any}(
        "PID_Flag" => true, "R_gate" => 1.5, "R_elec" => 2.5, "Tt" => 3.5, "Td" => 4.5,
        "K2" => 5.5, "Ki" => 6.5, "K1" => 7.5, "Tf" => 8.5, "Kg" => 9.5, "Tp" => 10.5,
        "V_lim" => (min = -12.5, max = 11.5), "G_lim" => (min = 14.5, max = 13.5),
        "gate_curve" => [(x = k + 0.5, y = k + 1.5) for k in 16:2:22],
        "h0" => 28.5, "q_nl" => 29.5, "Tw" => 30.5, "At" => 31.5, "D_turb" => 32.5,
        "T_rate" => 33.5, "db" => 34.5,
    )
    values[35] = 0.1
    @test_logs (:warn, r"HYG3.*hysteresis") dyr_record("'HYG3' 1 1", values)

    values = dyr_numbers(26)
    values[[2, 21]] .= 0.0
    values[18] = -18.5
    rec = @test_logs dyr_record("'HYGOVR1' 1", values)
    @test dyr_type(rec, "turbine_governor_dynamics") == "HYGOVR"
    @test governor(rec) == Dict{String, Any}(
        "db" => 1.5, "Td" => 3.5, "T1" => 4.5, "T2" => 5.5, "T3" => 6.5, "T4" => 7.5,
        "T5" => 8.5, "T6" => 9.5, "T7" => 10.5, "T8" => 11.5, "Ki" => 12.5, "R" => 13.5,
        "Tt" => 14.5, "Kg" => 15.5, "Tp" => 16.5, "V_lim" => (min = -18.5, max = 17.5),
        "G_lim" => (min = 20.5, max = 19.5), "P_lim" => (min = -99.0, max = 99.0),
        "Tw" => 22.5, "At" => 23.5, "D_turb" => 24.5, "q_nl" => 25.5, "T_rate" => 26.5,
    )
    values[21] = 0.1
    @test_logs (:warn, r"HYGOVR1.*dead band") dyr_record("'HYGOVR1' 1", values)
end

@testset "dyr: compensation of the exciter" begin
    injection(id, values) = dyr_fields(dyr_record(id, values), "dynamic_injection")
    @test injection("'COMP' 1", [0.05]) ==
          Dict{String, Any}("R_comp" => 0.0, "X_comp" => 0.05)
    @test injection("'IEEEVC' 1", [0.01, 0.05]) ==
          Dict{String, Any}("R_comp" => -0.01, "X_comp" => -0.05)
    rec = dyr_record("'IEEET1' 1", [dyr_numbers(9); 0; dyr_numbers(4)])
    @test !PFP.has_component(rec, "dynamic_injection")
    @test_throws DataFormatError dyr_record("'COMP' 1", ["0.05 /\n101 'IEEEVC' 1 0.0 0.05"])
end

@testset "dyr: stabilizers PSS2A, PSS2B and PSS2C" begin
    inputs = [1, 0, 3, 7, 5, 2]
    common = Dict{String, Any}(
        "input_code_1" => 1, "remote_bus_control_1" => 0, "input_code_2" => 3,
        "remote_bus_control_2" => 7, "M_rtf" => 5, "N_rtf" => 2, "Tw1" => 1.5,
        "Tw2" => 2.5, "T6" => 3.5, "Tw3" => 4.5, "Tw4" => 5.5, "T7" => 6.5,
        "Ks2" => 7.5,
        "Ks3" => 8.5, "T8" => 9.5, "T9" => 10.5, "Ks1" => 11.5, "T1" => 12.5,
        "T2" => 13.5,
        "T3" => 14.5, "T4" => 15.5,
    )
    third_block = Dict{String, Any}(
        "T10" => 16.5, "T11" => 17.5, "Vs1_lim" => [19.5, 18.5],
        "Vs2_lim" => [21.5, 20.5],
        "Vst_lim" => [23.5, 22.5],
    )
    for (model, n, others) in (
        ("PSS2A", 17, Dict{String, Any}("Vst_lim" => [17.5, 16.5])),
        ("PSS2B", 23, third_block),
        (
            "PSS2C",
            29,
            merge(
                third_block,
                Dict{String, Any}(
                    "T12" => 24.5, "T13" => 25.5, "PSS_Hysteresis_param" => [27.5, 26.5],
                    "Xcomp" => 28.5, "Tcomp" => 29.5,
                ),
            ),
        ),
    )
        rec = dyr_record("'$model' 1", [inputs; dyr_numbers(n)])
        @test dyr_type(rec, "power_system_stabilizer_dynamics") == model
        @test dyr_fields(rec, "power_system_stabilizer_dynamics") == merge(common, others)
    end
end

@testset "dyr: user-written models" begin
    header = "101 'USRMDL' 1 'REGFMB1U' 101 1 6 25 14 17"
    values = join([0, 1, 0, 1, 1, 0, dyr_numbers(25)...], " ")
    parsed = PFP.parse_dyr_text("$header $values /")
    @test only(keys(parsed[101])) == ("REGFMB1U", "1")
    @test length(parsed[101][("REGFMB1U", "1")]) == 31
    rec = PFP.assemble_dyr(parsed)[101]["1"]
    @test rec.kind == :inverter
    for (class, type, fields) in (
        (
            "active_power_control",
            "ActiveGridFormingControllerB",
            Dict{String, Any}(
                "wFlag" => false,
                "FFlag" => true,
                "mp" => 4.5,
                "Tp" => 11.5,
                "H" => 12.5,
                "D1" => 13.5,
                "D2" => 14.5,
                "wD" => 15.5,
                "dw_lim" => (min = 6.5, max = 5.5),
                "TPf" => 20.5,
            ),
        ),
        (
            "reactive_power_control",
            "ReactiveGridFormingControllerB",
            Dict{String, Any}(
                "VdrpFlag" => true,
                "QVFlag" => false,
                "mq" => 1.5,
                "TQf" => 21.5,
            ),
        ),
        (
            "inner_control",
            "GridFormingVoltageControllerB",
            Dict{String, Any}(
                "PQFlag" => true,
                "ESFlag" => false,
                "kpv" => 2.5,
                "kiv" => 3.5,
                "ImaxSS" => 16.5,
                "kf" => 17.5,
                "kI" => 18.5,
                "Ke" => 24.5,
                "TVf" => 22.5,
                "TIf" => 23.5,
            ),
        ),
        (
            "reference_frame_rotation",
            "LimitedPLL",
            Dict{String, Any}(
                "kp_pll" => 7.5,
                "ki_pll" => 8.5,
                "dw_lim" => (min = 10.5, max = 9.5),
                "V_frz" => 25.5,
            ),
        ),
        (
            "converter",
            "GridFormingConverter",
            Dict{String, Any}(
                "ImaxF" => 19.5,
            ),
        ),
        # The impedance of the unit is in the RAW file.
        ("filter", "RLFilter", Dict{String, Any}()),
    )
        @test dyr_type(rec, class) == type
        @test dyr_fields(rec, class) == fields
    end
    @test_throws DataFormatError PFP.parse_dyr_text("$header $values 1.0 /")
    @test_throws DataFormatError PFP.parse_dyr_text("101 'USRMDL' 1 /")
    @test_logs (:warn, r"OTHER.*not supported") PFP.assemble_dyr(
        PFP.parse_dyr_text("101 'USRMDL' 1 'OTHER' 101 1 0 1 0 0 2.5 /"),
    )
end

# PFFLAG, VFLAG, QFLAG, PFLAG, PQFLAG and VcmpFlag, then 77 values. Each table has two points.
function reecd_values(flags)
    values = dyr_numbers(77)
    values[34:49] .= 0.0
    values[54:69] .= 0.0
    return [flags; values]
end
const REECD = "101 'USRMDL' 1 'REECDU1' 102 0 6 77 7 20 "
const REPCA = "101 'REPCA1' 1 0 0 0 5 1 0 1 $(join(8:34, " ")) /\n"
reecd_record(flags; plant = "") = PFP.assemble_dyr(
    PFP.parse_dyr_text("$plant$REECD$(join(reecd_values(flags), " ")) /"),
)[101]["1"]

@testset "dyr: electrical control REEC_D" begin
    rec = reecd_record([0, 1, 1, 0, 1, 0])
    @test dyr_type(rec, "active_power_control") == "ActiveRenewableControllerAD"
    @test dyr_fields(rec, "active_power_control") == Dict{String, Any}(
        "Plant_Flag" => false, "P_Flag" => false, "dP_lim" => (min = 25.5, max = 24.5),
        "P_lim_inner" => (min = 27.5, max = 26.5), "T_pord" => 29.5,
    )
    @test dyr_type(rec, "reactive_power_control") == "ReactiveRenewableControllerAD"
    @test dyr_fields(rec, "reactive_power_control") == Dict{String, Any}(
        "Plant_Flag" => false, "PF_Flag" => false, "V_Flag" => true, "T_p" => 13.5,
        "Q_lim_inner" => (min = 15.5, max = 14.5), "V_lim" => (min = 17.5, max = 16.5),
        "K_qp" => 18.5, "K_qi" => 19.5, "V_ref1" => 22.5,
    )
    @test dyr_type(rec, "inner_control") == "RECurrentControlD"
    @test dyr_fields(rec, "inner_control") == Dict{String, Any}(
        "Q_Flag" => true, "PQ_Flag" => true, "VC_Flag" => false,
        "Vdip_lim" => (min = 1.5, max = 2.5), "T_rv" => 3.5,
        "dbd_pnts" => (dbd1 = 4.5, dbd2 = 5.5), "K_qv" => 6.5,
        "Iqinj_lim" => (min = 8.5, max = 7.5), "V_ref0" => 9.5, "Iq_frz" => 10.5,
        "T_hld" => 11.5, "T_hld2" => 12.5, "K_vp" => 20.5, "K_vi" => 21.5, "T_iq" => 23.5,
        "I_max" => 28.5, "VDL_q" => [(x = 30.5, y = 31.5), (x = 32.5, y = 33.5)],
        "VDL_p" => [(x = 50.5, y = 51.5), (x = 52.5, y = 53.5)], "R_c" => 70.5,
        "X_c" => 71.5, "T_r1" => 72.5, "K_c" => 73.5, "Ke" => 74.5,
        "V_blk_lim" => (min = 75.5, max = 76.5), "T_blk" => 77.5,
    )
    # The control of the reactive power has no effect without the voltage control after it.
    rec = reecd_record([0, 1, 0, 0, 1, 0])
    @test !dyr_fields(rec, "reactive_power_control")["V_Flag"]
    @test_throws DataFormatError reecd_record([0, 2, 0, 0, 1, 0])

    rec = reecd_record([0, 1, 1, 0, 1, 0]; plant = REPCA)
    for class in OUTER_CONTROLS
        @test endswith(dyr_type(rec, class), "AD")
        @test dyr_fields(rec, class)["Plant_Flag"]
        @test dyr_fields(rec, class)["branch_id_control"] == "5"
    end
    @test dyr_fields(rec, "active_power_control")["K_pg"] == 23.0
    @test dyr_fields(rec, "active_power_control")["T_pord"] == 29.5
end

# The order of the values follows the script of PNNL for its public REGFM_A1 cases.
@testset "dyr: grid-forming inverter REGFM_A1" begin
    record(flags, numbers) = PFP.assemble_dyr(
        PFP.parse_dyr_text("401 'REGFMA1' 1 $(join([flags; numbers], " ")) /"),
    )[401]["1"]
    rec = record([1, 0], dyr_numbers(18))
    @test rec.kind == :inverter
    for (class, type, fields) in (
        (
            "active_power_control",
            "ActiveGridFormingControllerA",
            Dict{String, Any}(
                "TPf" => 1.5, "P_lim" => (min = 8.5, max = 7.5), "mp" => 11.5,
                "kppmax" => 13.5, "kipmax" => 14.5,
            ),
        ),
        (
            "reactive_power_control",
            "ReactiveGridFormingControllerA",
            Dict{String, Any}(
                "QVFlag" => false, "TQf" => 2.5, "Q_lim" => (min = 10.5, max = 9.5),
                "mq" => 12.5, "kpqmax" => 15.5, "kiqmax" => 16.5,
            ),
        ),
        (
            "inner_control",
            "GridFormingVoltageControllerA",
            Dict{String, Any}(
                "VFlag" => true, "TVf" => 3.5, "E_lim" => (min = 6.5, max = 5.5),
                "kpv" => 17.5, "kiv" => 18.5,
            ),
        ),
        ("converter", "GridFormingConverter", Dict{String, Any}("ImaxF" => 4.5)),
        # The impedance of the unit is in the RAW file.
        ("filter", "RLFilter", Dict{String, Any}()),
    )
        @test dyr_type(rec, class) == type
        @test dyr_fields(rec, class) == fields
    end
    @test dyr_type(rec, "reference_frame_rotation") == "FixedFrequency"
    # A record with only one flag has all its values one place before.
    @test_throws DataFormatError record(
        [0],
        [0.02, 0.02, 0.02, 2.0, 1.2, 0, 1, 0, 1, -1,
            0.01, 0.05, 0.01, 0.1, 3, 20, 0, 6],
    )
end

# Bus, PFFLAG, VFLAG, QFLAG and PQFLAG, then 45 values. Each table has two points.
function reecc_record(flags; soc = [0.5, 0.8, 0.2], plant = "")
    values = dyr_numbers(45)
    values[30:33] .= 0.0
    values[38:41] .= 0.0
    values[43:45] = soc
    text = "$(plant)101 'REECC1' 1 0 $(join([flags; values], " ")) /"
    return PFP.assemble_dyr(PFP.parse_dyr_text(text))[101]["1"]
end

@testset "dyr: electrical control of a battery REEC_C" begin
    rec = @test_logs reecc_record([0, 1, 1, 0])
    @test dyr_type(rec, "active_power_control") == "ActiveRenewableControllerAD"
    @test dyr_fields(rec, "active_power_control") == Dict{String, Any}(
        "Plant_Flag" => false, "P_Flag" => false, "dP_lim" => (min = 21.5, max = 20.5),
        "P_lim_inner" => (min = 23.5, max = 22.5), "T_pord" => 25.5,
    )
    @test dyr_type(rec, "reactive_power_control") == "ReactiveRenewableControllerAD"
    @test dyr_fields(rec, "reactive_power_control") == Dict{String, Any}(
        "Plant_Flag" => false, "PF_Flag" => false, "V_Flag" => true, "T_p" => 10.5,
        "Q_lim_inner" => (min = 12.5, max = 11.5), "V_lim" => (min = 14.5, max = 13.5),
        "K_qp" => 15.5, "K_qi" => 16.5, "V_ref1" => 0.0,
    )
    @test dyr_type(rec, "inner_control") == "RECurrentControlD"
    @test dyr_fields(rec, "inner_control") == Dict{String, Any}(
        "Q_Flag" => true, "PQ_Flag" => false, "VC_Flag" => false,
        "Vdip_lim" => (min = 1.5, max = 2.5), "T_rv" => 3.5,
        "dbd_pnts" => (dbd1 = 4.5, dbd2 = 5.5), "K_qv" => 6.5,
        "Iqinj_lim" => (min = 8.5, max = 7.5), "V_ref0" => 9.5,
        "K_vp" => 17.5, "K_vi" => 18.5, "T_iq" => 19.5, "I_max" => 24.5,
        "VDL_q" => [(x = 26.5, y = 27.5), (x = 28.5, y = 29.5)],
        "VDL_p" => [(x = 34.5, y = 35.5), (x = 36.5, y = 37.5)],
        # The battery charges with the same limit, and has no compensation, hold or block.
        "Ke" => 1.0, "T_r1" => 3.5, "R_c" => 0.0, "X_c" => 0.0, "K_c" => 0.0,
        "Iq_frz" => 0.0, "T_hld" => 0.0, "T_hld2" => 0.0,
        "V_blk_lim" => (min = -1.0, max = 2.0), "T_blk" => 0.0,
    )
    # The control of the reactive power has no effect without the voltage control after it.
    @test !dyr_fields(reecc_record([0, 1, 0, 0]), "reactive_power_control")["V_Flag"]

    rec = reecc_record([0, 1, 1, 0]; plant = REPCA)
    for class in OUTER_CONTROLS
        @test endswith(dyr_type(rec, class), "AD")
        @test dyr_fields(rec, class)["Plant_Flag"]
    end
    for soc in ([0.8, 0.8, 0.2], [0.1, 0.8, 0.2])
        @test_logs (:warn, r"bus 101.*state of charge") reecc_record([0, 1, 1, 0]; soc)
    end
end

@testset "dyr: electrical control REEC_B without a plant control" begin
    reecb = "101 'REECB1' 1 0 0 0 0 1 $(join(6:30, " ")) /\n"
    record(text) = PFP.assemble_dyr(PFP.parse_dyr_text(text))[101]["1"]
    rec = record(reecb)
    for class in OUTER_CONTROLS
        @test endswith(dyr_type(rec, class), "AB")
        @test !dyr_fields(rec, class)["Plant_Flag"]
        @test isempty(
            intersect(keys(dyr_fields(rec, class)), PFP.DYR_PLANT_FIELDS[class]),
        )
    end
    @test dyr_fields(record(reecb * REPCA), "active_power_control")["Plant_Flag"]
    # A plant control needs an electrical control, and only one.
    @test_throws r"lacks fields" record(REPCA)
    @test_throws r"has both" record(
        "$reecb$REECD$(join(reecd_values([0, 0, 0, 0, 1, 0]), " ")) /",
    )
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
