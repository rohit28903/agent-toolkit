# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0
#
# Trustee attestation service (AS) policy for the disk-key Trustee of intel-tdx-encrypted-disks.md.
# Derived from Trustee v0.23.0's default CPU policy (attestation-service/src/ear_token/ear_default_policy_cpu.rego,
# Apache-2.0), Intel TDX part only. Upload it with:
#   kbs-client --url "$KBS_URL" --cert-file "$KBS_CERT" config --admin-token-file "$KBS_ADMIN_TOKEN" \
#     set-attestation-policy --type rego --id default_cpu --policy-file fde-attestation-policy.rego
#
# It grades a TD by the reference values in Trustee's RVPS (kbs-client set-reference-value --type sample):
#   hardware      2 (genuine):  an Intel TDX quote; the TDX module (mr_seam) approved; TCB status UpToDate;
#                               collateral not expired
#   configuration 2 (approved): not a debug TD, not migratable; the TD attributes, the CPU features (xfam), the
#                               firmware's configuration (rtmr_0) and MRCONFIGID approved
#   executables   3 (approved): the firmware (mr_td), rtmr_1 and rtmr_2 approved
# Anything else keeps the defaults (97 / 36 / 33) and is not "affirming".
# With Canonical's OVMF.tdx.fd in direct boot, rtmr_1 doesn't cover the kernel and rtmr_2 covers only the initrd,
# not the kernel command line: see "The known gap" in intel-tdx-encrypted-disks.md.
package policy

import rego.v1

default executables := 33

default hardware := 97

default configuration := 36

default file_system := 0

default instance_identity := 0

default runtime_opaque := 0

default storage_opaque := 0

default sourced_data := 0

trust_claims := {
	"executables": executables,
	"hardware": hardware,
	"configuration": configuration,
	"file-system": file_system,
	"instance-identity": instance_identity,
	"runtime-opaque": runtime_opaque,
	"storage-opaque": storage_opaque,
	"sourced-data": sourced_data,
}

executables := 3 if {
	input.tdx
	input.tdx.quote.body.mr_td in query_reference_value("mr_td")
	input.tdx.quote.body.rtmr_1 in query_reference_value("rtmr_1")
	input.tdx.quote.body.rtmr_2 in query_reference_value("rtmr_2")
}

hardware := 2 if {
	input.tdx
	input.tdx.quote.header.tee_type == "81000000"
	input.tdx.quote.header.vendor_id == "939a7233f79c4ca9940a0db3957f0607"
	input.tdx.quote.body.mr_seam in query_reference_value("mr_seam")
	tcb_ok
	input.tdx.collateral_expiration_status == "0"
}

configuration := 2 if {
	input.tdx
	input.tdx.td_attributes.debug == false
	input.tdx.td_attributes.migratable == false
	input.tdx.quote.body.td_attributes in query_reference_value("td_attributes")
	input.tdx.quote.body.xfam in query_reference_value("xfam")
	input.tdx.quote.body.rtmr_0 in query_reference_value("rtmr_0")
	input.tdx.quote.body.mr_config_id in query_reference_value("mr_config_id")
}

tcb_ok if input.tdx.tcb_status == "UpToDate"

# If Intel reports your platform's TCB as OutOfDate and you accept that until you update it, allow it from a
# TCB date you choose (the tested node used such an exception). Remove the rule when the platform is updated.
# tcb_ok if {
# 	input.tdx.tcb_status == "OutOfDate"
# 	time.parse_rfc3339_ns(input.tdx.tcb_date) >= time.parse_rfc3339_ns("<YYYY-MM-DD>T00:00:00Z")
# }
