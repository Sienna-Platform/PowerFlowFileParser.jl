# Made-up records. Buses: 1 REF, 2 PV with a local generator, 3 PQ, 4 PV whose generator
# regulates bus 3, 5 PV whose generator is out of service.
function _v33_case(; branches = "", transformers = "", dc = "", ref_status = 1)
    bus(i, ide, vm) = "$i,'BUS$i', 230.0, $ide, 1, 1, 1, $vm, 0.0\n"
    gen(i, vs, ireg, stat) =
        "$i,'1', 10.0, 0.0, 50.0, -50.0, $vs, $ireg, 100.0, 0.0, 0.1, 0.0, 0.0, 1.0, " *
        "$stat\n"
    text = string(
        "0, 100.0, 33, 0, 0, 60.0\nmade-up case\n\n",
        bus(1, 3, 1.011), bus(2, 2, 1.022), bus(3, 1, 1.033), bus(4, 2, 1.044),
        bus(5, 2, 1.055),
        "0 / END OF BUS DATA, BEGIN LOAD DATA\n",
        "0 / END OF LOAD DATA, BEGIN FIXED SHUNT DATA\n",
        "0 / END OF FIXED SHUNT DATA, BEGIN GENERATOR DATA\n",
        gen(1, 1.05, 0, ref_status), gen(2, 1.02, 0, 1), gen(4, 1.014, 3, 1),
        gen(5, 1.03, 0, 0),
        "0 / END OF GENERATOR DATA, BEGIN BRANCH DATA\n",
        branches,
        "0 / END OF BRANCH DATA, BEGIN TRANSFORMER DATA\n",
        transformers,
        "0 / END OF TRANSFORMER DATA, BEGIN AREA DATA\n",
        "0 / END OF AREA DATA, BEGIN TWO-TERMINAL DC DATA\n",
        dc,
        "0 / END OF TWO-TERMINAL DC DATA, BEGIN VSC DC LINE DATA\n",
        "Q\n",
    )
    return mktempdir() do dir
        path = joinpath(dir, "case.raw")
        write(path, text)
        return PFP.PowerModelsData(path)
    end
end

_line_record(i, j, ckt, met; x = 0.1) =
    "$i, $j, '$ckt', 0.0, $x, 0.0, 100.0, 100.0, 100.0, 0.0, 0.0, 0.0, 0.0, 1, $met\n"

_transformer_record(i, j, nmetr) =
    "$i, $j, 0, '1', 1, 1, 1, 0.0, 0.0, $nmetr, 'T$i$j', 1\n" *
    "0.0, 0.1, 100.0\n1.0, 0.0, 0.0, 100.0\n1.0, 0.0\n"

function _dc_record(name, meter)
    converter(bus) =
        "$bus, 1, 15.0, 10.0, 0.0, 5.0, 230.0, 1.0, 1.0, 1.1, 0.9, 0.00625, 0, 0, 0, " *
        "'1', 0.0\n"
    return "'$name', 1, 5.0, 100.0, 400.0, 0.0, 0.0, 0.0, $meter, 0.0, 20, 1.0\n" *
           converter(1) * converter(2)
end

# The bus number at the metered end, which a turned line must keep.
function _metered_buses(pm)
    bus = Dict("from" => "f_bus", "to" => "t_bus")
    return Dict(
        String(strip(d["source_id"][4])) => d[bus[d["ext"]["metered_end"]]] for
        d in values(pm.data["branch"])
    )
end

@testset "metered_end: v33 lines, also turned and zero-impedance" begin
    pm = _v33_case(;
        branches = _line_record(1, 2, "A", 1) * _line_record(1, 3, "B", 2) *
                   _line_record(2, 1, "C", 1) * _line_record(3, 1, "D", 2) *
                   _line_record(2, 3, "E", 2; x = 0.0),
    )
    buses = _metered_buses(pm)
    @test buses == Dict("A" => 1, "B" => 3, "C" => 2, "D" => 1, "E" => 3)
    sys = PFP.build_openapi_system(pm)
    switch = only(PFP.get_components(sys, "DiscreteControlledACBranch"))
    @test PFP.get_ext(sys, PFP.get_value(switch, :id))["metered_end"] == "to"
end

@testset "metered_end: a switch in the branch section, MET = '$met'" for (met, expected) in
                                                                         (
    ("", "from"), (1, "from"), (2, "to"))
    pm = _v33_case(; branches = _line_record(1, 2, "@1", met))
    @test only(values(pm.data["breaker"]))["ext"]["metered_end"] == expected
end

@testset "metered_end: a negative J marks bus J" begin
    pm = _v33_case(; branches = _line_record(1, -2, "A", 1))
    @test _metered_buses(pm) == Dict("A" => 2)
end

@testset "metered_end: two-winding transformer NMETR names the other end" begin
    pm = _v33_case(;
        transformers = _transformer_record(1, 2, 1) * _transformer_record(1, 3, 2),
    )
    sys = PFP.build_openapi_system(pm)
    ends = Dict(
        d["ext"]["NMETR"] => d["ext"]["metered_end"] for d in values(pm.data["branch"])
    )
    @test ends == Dict(1 => "to", 2 => "from")
    for t in PFP.get_components(sys, "TwoWindingTransformer")
        @test haskey(PFP.get_ext(sys, PFP.get_value(t, :id)), "metered_end")
    end
end

@testset "metered_end: two-terminal DC METER, default the inverter" begin
    pm = _v33_case(;
        dc = _dc_record("DCR", "'R'") * _dc_record("DCI", "'I'") * _dc_record("DCD", ""),
    )
    ends = Dict(
        d["source_id"][4] => d["ext"]["metered_end"] for d in values(pm.data["dcline"])
    )
    @test ends == Dict("DCR" => "from", "DCI" => "to", "DCD" => "to")
    sys = PFP.build_openapi_system(pm)
    written = [
        PFP.get_ext(sys, PFP.get_value(c, :id))["metered_end"] for
        c in PFP.get_components(sys, "TwoTerminalLCCLine")
    ]
    @test sort(written) == ["from", "to", "to"]
end

@testset "metered_end: v35 lines and switching devices" begin
    file = joinpath(@__DIR__, "fixtures", "synthetic_v35_two_terminal_dc.raw")
    text = read_fixture(file)
    # The second branch record gets MET = 2.
    text = replace(text, r"('BRANCH_2_3 .*?0\.00000,1),1," => s"\1,2,")
    text = replace(
        text,
        "0 / END OF SYSTEM SWITCHING DEVICE DATA" =>
            "1, 3, '1 ', 0.0001, 100.0, 100.0, 100.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, " *
            "0.0, 0.0, 0.0, 1, 1, 2, 2, 'SW13'\n0 / END OF SYSTEM SWITCHING DEVICE DATA",
    )
    pm = mktempdir() do dir
        path = joinpath(dir, "v35.raw")
        write(path, text)
        return PFP.PowerModelsData(path)
    end
    ends = Dict(
        (d["source_id"][2], d["source_id"][3]) => d["ext"]["metered_end"] for
        d in values(pm.data["branch"])
    )
    # Branch 2-3 joins two voltage levels, so it becomes a transformer and keeps the end.
    @test ends == Dict((1, 2) => "from", (2, 3) => "to")
    @test only(values(pm.data["breaker"]))["ext"]["metered_end"] == "to"
    @test only(values(pm.data["dcline"]))["ext"]["metered_end"] == "to"
end

function _setpoints(sys)
    return Dict(
        PFP.get_value(b, :number) => PFP.get_value(b, :voltage_setpoint) for
        b in PFP.get_components(sys, "ACBus")
    )
end

@testset "A PV or REF bus without a device target takes VM" begin
    lines = prod(_line_record(1, j, "1", 1) for j in 2:5)
    setpoints = _setpoints(PFP.build_openapi_system(_v33_case(; branches = lines)))
    # Local generators keep VS, and the regulated PQ bus 3 keeps its own target.
    @test setpoints[1] == 1.05
    @test setpoints[2] == 1.02
    @test setpoints[3] == 1.014
    @test setpoints[4] == 1.044
    @test setpoints[5] == 1.055
    pm = _v33_case(; branches = lines, ref_status = 0)
    @test _setpoints(PFP.build_openapi_system(pm))[1] == 1.011
end
