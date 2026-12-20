package profile

import (
	"encoding/json"
	"strconv"
	"strings"

	pb "dev.shisheng.homoproxy/gateway/api/control"
)

// Build the node list from the approved source, before the compiler adds
// private peer routes. Never project credentials or subscription test URLs.
func LatencyRequest(raw string, in *pb.LatencyRequest) (*pb.LatencyRequest, bool) {
	if len(in.Tags) > 8193 || in.TimeoutMs > 60000 || len(in.Url) > 4096 || in.Url != "" && !safeURL(in.Url, true) {
		return nil, false
	}
	type destination struct{ Tag string }
	var doc struct {
		Outbounds []destination
		Endpoints []destination
		Route     struct{ Final string }
	}
	if json.Unmarshal([]byte(raw), &doc) != nil {
		return nil, false
	}
	out := &pb.LatencyRequest{Url: in.Url, TimeoutMs: in.TimeoutMs}
	visible := make(map[string]bool)
	add := func(tag string) {
		if !validTag(tag) || strings.Contains(tag, "://") || strings.Contains(tag, "@") && strings.Contains(tag, ":") {
			return
		}
		visible[tag] = true
		if len(in.Tags) == 0 {
			out.Tags = append(out.Tags, tag)
		}
	}
	for _, list := range [][]destination{doc.Outbounds, doc.Endpoints} {
		for i, item := range list {
			if item.Tag == "" {
				item.Tag = strconv.Itoa(i)
			}
			add(item.Tag)
		}
	}
	if len(doc.Outbounds) == 0 && (doc.Route.Final == "" || doc.Route.Final == "direct") && !visible["direct"] {
		add("direct")
	}
	for _, tag := range in.Tags {
		seen, ok := visible[tag]
		if !ok {
			return nil, false
		}
		if seen {
			out.Tags = append(out.Tags, tag)
			visible[tag] = false
		}
	}
	return out, true
}
