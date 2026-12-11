{{flutter_js}}
{{flutter_build_config}}

// The default bootstrap, plus taking down the splash of index.html once the
// app runs.
_flutter.loader.load({
  onEntrypointLoaded: async (engineInitializer) => {
    const appRunner = await engineInitializer.initializeEngine();
    await appRunner.runApp();
    document.getElementById('splash')?.remove();
  },
});
