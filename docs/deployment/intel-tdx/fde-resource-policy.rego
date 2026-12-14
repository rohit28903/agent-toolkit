# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0
#
# Trustee KBS resource policy: release each encrypted TD's disk key only to that TD.
# Upload it with:
#   kbs-client --url "$KBS_URL" --cert-file "$KBS_CERT" config --admin-token-file "$KBS_ADMIN_TOKEN" \
#     set-resource-policy --policy-file fde-resource-policy.rego
# It REPLACES the KBS's whole resource policy: keep (or add here) the rules for every other resource this
# Trustee serves.
#
#   agtlk/fde/<id>  -> only the TD bound to <id> in fde_bindings: its attestation token must be affirming, and
#                      its quote must show exactly these measurements. rtmr_0 includes the KBS URL and key id
#                      enrolled into the firmware, so each image has its own value.
#   default/key/1   -> any approved TD (the platform's attestation check reads this test resource; delete the
#                      rule if this Trustee doesn't serve it)
#   anything else   -> refused
#
# A new encrypted image (new key id) needs a new row in fde_bindings, with the values from its first boot,
# which this policy refuses (see "Approve the image's measurements" in intel-tdx-encrypted-disks.md).
package policy

import rego.v1

default allow := false

cpu := input.submods.cpu0

body := cpu.ear_attester_claims.claims.quote.body

path := data["resource-path"]

# An approved Intel TDX TD: the attestation policy "default" graded it hardware 2 (genuine, up to date),
# configuration 2 (approved configuration) and executables 3 (approved firmware, kernel, initrd, command line).
# Adjust this rule if your attestation policy grades approved TDs differently; the binding below doesn't depend
# on it.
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
	path == ["default", "key", "1"]
}

allow if {
	approved_td
	count(path) == 3
	path[0] == "agtlk"
	path[1] == "fde"
	want := fde_bindings[path[2]]
	every k, v in want {
		body[k] == v
	}
}
