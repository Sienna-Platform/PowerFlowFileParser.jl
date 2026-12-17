% Two-bus case whose PV and REF buses have a VM that differs from the generator setpoint VG.
% Bus 1 is the REF bus at VM 1.02 with VG 1.05. Bus 2 is a PV bus at VM 0.97 whose only
% generator, with VG 1.01, is out of service.
function mpc = matpower_pv_setpoints
mpc.version = '2';
mpc.baseMVA = 100.0;
mpc.bus = [
	1	3	0.0	0.0	0.0	0.0	1	1.02	0.0	230.0	1	1.1	0.9;
	2	2	50.0	10.0	0.0	0.0	1	0.97	-3.0	230.0	1	1.1	0.9;
];
mpc.gen = [
	1	50.0	12.0	100.0	-100.0	1.05	100.0	1	200.0	0.0;
	2	0.0	0.0	50.0	-50.0	1.01	100.0	0	100.0	0.0;
];
mpc.branch = [
	1	2	0.01	0.1	0.02	250.0	250.0	250.0	0.0	0.0	1	-30.0	30.0;
];
mpc.gencost = [
	2	0.0	0.0	3	0.0	10.0	0.0;
	2	0.0	0.0	3	0.0	10.0	0.0;
];
