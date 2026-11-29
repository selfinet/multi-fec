# wgdual — static build like multi-fec-dist (no runtime dependencies on the target)
CXX      ?= g++
CXXFLAGS ?= -O2 -std=c++11 -Wall -Wextra -Wno-missing-field-initializers
all: wgdual
wgdual: wgdual.cpp ../siphash.h
	$(CXX) $(CXXFLAGS) -static -o $@ wgdual.cpp
	strip $@
clean:
	rm -f wgdual
.PHONY: all clean
