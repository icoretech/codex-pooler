export const OAuthRelinkDialog = {
	mounted() {
		// The initial HTML is already open for a direct link. Move it into
		// the modal top layer once LiveView owns its dismissal.
		this.el.close();
		this.el.showModal();
	},
	updated() {
		// Choosing a method replaces the focused button with the next step.
		if (!this.el.contains(this.el.ownerDocument.activeElement)) {
			this.el.querySelector("[autofocus]").focus();
		}
	},
	destroyed() {
		this.el.ownerDocument
			.getElementById(this.el.dataset.returnFocus)
			?.focus({ preventScroll: true });
	},
};
