# make <step> CHAPTER=NN runs chapters/NN-<slug>/run.sh <step>, which logs to chapters/NN-<slug>/logs/.
STEPS := up apply observe down
CHAPTER ?=
CHAPTER_DIR := $(wildcard chapters/$(CHAPTER)-*)

.PHONY: $(STEPS) env test check-chapter

$(STEPS): check-chapter
	bash $(CHAPTER_DIR)/run.sh $@

check-chapter:
	@test -n "$(CHAPTER)" || { echo "usage: make <$(STEPS)> CHAPTER=NN" >&2; exit 2; }
	@test -f "$(CHAPTER_DIR)/run.sh" || { echo "no chapters/$(CHAPTER)-*/run.sh" >&2; exit 2; }

# CLIs on macOS, tracing tools in the colima VM, kernel and Cilium sources, chapter 02 toolchain check.
env:
	bash hack/fetch-tools.sh
	bash hack/vm-tools.sh
	bash hack/fetch-src.sh
	bash hack/check-build-tools.sh

test:
	bash hack/tests/test-lib.sh
