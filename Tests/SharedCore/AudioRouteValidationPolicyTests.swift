import Testing

@Suite("Audio route validation policy")
struct AudioRouteValidationPolicyTests {
    @Test(arguments: [
        (AudioInputRouteState(builtInMicrophoneAvailable: true, routeHasInputs: false, routesBuiltInMicrophone: false), false, true),
        (AudioInputRouteState(builtInMicrophoneAvailable: false, routeHasInputs: false, routesBuiltInMicrophone: false), false, false),
        (AudioInputRouteState(builtInMicrophoneAvailable: true, routeHasInputs: true, routesBuiltInMicrophone: false), false, false),
        (AudioInputRouteState(builtInMicrophoneAvailable: false, routeHasInputs: false, routesBuiltInMicrophone: false), true, true),
    ])
    func defersOnlyWhileTheRouteIsBeingAppliedOrInterrupted(route: AudioInputRouteState, interruptionActive: Bool, defers: Bool) {
        #expect(AudioRouteValidationPolicy.shouldDeferBuiltInMicrophoneValidation(route: route, interruptionActive: interruptionActive) == defers)
    }
}
