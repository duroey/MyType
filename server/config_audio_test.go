package main

import "testing"

// TestAudioSessionDurationLimit accepts ten minutes with bounded setup and finalization time.
//
// Args:
//
//	t: Isolated test context using synthetic provider credentials.
func TestAudioSessionDurationLimit(t *testing.T) {
	for _, test := range []struct {
		name     string
		seconds  int64
		charge   int64
		accepted bool
	}{
		{name: "existing_default", seconds: 120, charge: 10000, accepted: true},
		{name: "ten_minute_recording", seconds: 600, charge: 50000, accepted: true},
		{name: "ten_minutes_with_headroom", seconds: 630, charge: 52500, accepted: true},
		{name: "beyond_headroom", seconds: 631, charge: 52584, accepted: false},
		{name: "zero_duration", seconds: 0, charge: 10000, accepted: false},
	} {
		t.Run(test.name, func(t *testing.T) {
			c := audioConfig(t)
			c.Audio.MaxSessionSeconds = test.seconds
			c.Audio.SessionChargeMicroUSD = test.charge
			err := c.validate()
			if (err == nil) != test.accepted {
				t.Fatalf("duration %d seconds accepted=%t, want %t: %v", test.seconds, err == nil, test.accepted, err)
			}
		})
	}
}

// TestTenMinuteAudioReservationRequiresFullCeilingPrice rejects underfunded long sessions.
//
// Args:
//
//	t: Isolated test context using hand-calculated microdollar expectations.
func TestTenMinuteAudioReservationRequiresFullCeilingPrice(t *testing.T) {
	for _, test := range []struct {
		name     string
		hourly   int64
		charge   int64
		accepted bool
	}{
		{name: "full_price", hourly: 300000, charge: 52500, accepted: true},
		{name: "one_microdollar_short", hourly: 300000, charge: 52499, accepted: false},
		{name: "old_two_minute_reservation", hourly: 300000, charge: 10000, accepted: false},
		{name: "fractional_price_rounded_down", hourly: 300001, charge: 52500, accepted: false},
		{name: "fractional_price_rounded_up", hourly: 300001, charge: 52501, accepted: true},
	} {
		t.Run(test.name, func(t *testing.T) {
			c := audioConfig(t)
			c.Audio.MaxSessionSeconds = 630
			c.Audio.PricePerHourMicroUSD = test.hourly
			c.Audio.SessionChargeMicroUSD = test.charge
			err := c.validate()
			if (err == nil) != test.accepted {
				t.Fatalf("hourly price %d with reservation %d accepted=%t, want %t: %v", test.hourly, test.charge, err == nil, test.accepted, err)
			}
		})
	}
}

// TestAudioResponseBudgetRemainsBounded permits long-session snapshots without unbounded output.
//
// Args:
//
//	t: Isolated test context exercising the production configuration validator.
func TestAudioResponseBudgetRemainsBounded(t *testing.T) {
	for _, test := range []struct {
		name     string
		bytes    int64
		accepted bool
	}{
		{name: "one_complete_message", bytes: 262144, accepted: true},
		{name: "ten_minute_response_budget", bytes: 536870912, accepted: true},
		{name: "over_total_budget", bytes: 536870913, accepted: false},
		{name: "smaller_than_one_message", bytes: 262143, accepted: false},
	} {
		t.Run(test.name, func(t *testing.T) {
			c := audioConfig(t)
			c.Audio.MaxFrameBytes = 262144
			c.Audio.MaxSessionResponseBytes = test.bytes
			err := c.validate()
			if (err == nil) != test.accepted {
				t.Fatalf("response budget %d accepted=%t, want %t: %v", test.bytes, err == nil, test.accepted, err)
			}
		})
	}
}
