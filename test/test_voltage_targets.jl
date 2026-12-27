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
