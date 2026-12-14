# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0
#
# Trustee KBS resource policy for the disk-key Trustee: release each encrypted TD's disk key only to that TD.
# Upload it with:
#   kbs-client --url "$KBS_URL" --cert-file "$KBS_CERT" config --admin-token-file "$KBS_ADMIN_TOKEN" \
#     set-resource-policy --policy-file fde-resource-policy.rego
# It REPLACES the KBS's whole resource policy. make-encrypted-image.sh uploads it (RESOURCE_POLICY) right before
# it stores a disk key: Trustee's default resource policy releases every resource to any TEE.
#
#   agtlk/fde/<id>  -> only the TD bound to <id> in fde_bindings: its attestation result must be affirming
#                      (fde-attestation-policy.rego), and its quote must show exactly the five bound measurements.
#                      rtmr_0 includes the KBS URL and key id enrolled into the firmware, so each image has its
#                      own value.
#   anything else   -> refused
#
# A row that lacks any of the five measurements releases nothing, and so does the placeholder row below.
# A new encrypted image (new key id) needs a new row, with the values from its first boot, which this policy
# refuses (see "Approve the image's measurements" in intel-tdx-encrypted-disks.md).
package policy

import rego.v1

default allow := false

cpu := input.submods.cpu0

body := cpu.ear_attester_claims.claims.quote.body

path := data["resource-path"]

# The measurements every binding row must name.
bound_measurements := {"mr_seam", "mr_td", "rtmr_0", "rtmr_1", "rtmr_2"}

# An approved Intel TDX TD: the attestation policy (fde-attestation-policy.rego, uploaded as "default_cpu")
# graded it hardware 2, configuration 2 and executables 3.
approved_td if {
	data.plugin == "resource"
	cpu.ear_status == "affirming"
	"default" in cpu.ear_appraisal_policy_ids
	cpu.ear_attester_claims.tee == "tdx"
	cpu.ear_trustworthiness_vector.hardware == 2
	cpu.ear_trustworthiness_vector.configuration == 2
	cpu.ear_trustworthiness_vector.executables == 3
}

# The measurements of one encrypted TD: copy them from its first (refused) boot.
# 96 lowercase hex digits each.
fde_td_1 := {
	"mr_seam": "<mr_seam of the TD>",
	"mr_td": "<mr_td of the TD>",
	"rtmr_0": "<rtmr_0 of the TD>",
	"rtmr_1": "<rtmr_1 of the TD>",
	"rtmr_2": "<rtmr_2 of the TD>",
}

# Key id (the last part of agtlk/fde/<id>, printed by make-encrypted-image.sh) -> the TD that may read it.
fde_bindings := {
	"root-0123456789abcdef": fde_td_1,
	# one row per encrypted image, e.g. "root-<id of image 2>": fde_td_2,
}

allow if {
	approved_td
	count(path) == 3
	path[0] == "agtlk"
	path[1] == "fde"
	want := fde_bindings[path[2]]
	every k in bound_measurements {
		body[k] == want[k]
	}
}
