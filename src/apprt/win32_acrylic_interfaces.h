// Microsoft.UI.winmd, Microsoft.WindowsAppSDK.InteractiveExperiences 2.6.5.
// These interface identities and method orders are stable WinRT contracts.
#pragma once
#include <inspectable.h>
#include <windows.ui.h>

struct WindowId { UINT64 value; };
static_assert(sizeof(WindowId) == 8, "WindowId ABI");
static_assert(sizeof(ABI::Windows::UI::Color) == 4, "Color ABI");

MIDL_INTERFACE("7C20A6AF-8EB3-5F08-BDFC-6D35E35DFE45") AcrylicProperties : IInspectable {
    virtual HRESULT STDMETHODCALLTYPE get_FallbackColor(ABI::Windows::UI::Color*) = 0;
    virtual HRESULT STDMETHODCALLTYPE put_FallbackColor(ABI::Windows::UI::Color) = 0;
    virtual HRESULT STDMETHODCALLTYPE get_LuminosityOpacity(float*) = 0;
    virtual HRESULT STDMETHODCALLTYPE put_LuminosityOpacity(float) = 0;
    virtual HRESULT STDMETHODCALLTYPE get_TintColor(ABI::Windows::UI::Color*) = 0;
    virtual HRESULT STDMETHODCALLTYPE put_TintColor(ABI::Windows::UI::Color) = 0;
    virtual HRESULT STDMETHODCALLTYPE get_TintOpacity(float*) = 0;
    virtual HRESULT STDMETHODCALLTYPE put_TintOpacity(float) = 0;
};
MIDL_INTERFACE("EBCCE1B9-0E0C-5431-AB0E-00F3F0669962") BackdropConfiguration : IInspectable {
    virtual HRESULT STDMETHODCALLTYPE get_HighContrastBackgroundColor(IInspectable**) = 0;
    virtual HRESULT STDMETHODCALLTYPE put_HighContrastBackgroundColor(IInspectable*) = 0;
    virtual HRESULT STDMETHODCALLTYPE get_IsHighContrast(boolean*) = 0;
    virtual HRESULT STDMETHODCALLTYPE put_IsHighContrast(boolean) = 0;
    virtual HRESULT STDMETHODCALLTYPE get_IsInputActive(boolean*) = 0;
    virtual HRESULT STDMETHODCALLTYPE put_IsInputActive(boolean) = 0;
    virtual HRESULT STDMETHODCALLTYPE get_Theme(INT32*) = 0;
    virtual HRESULT STDMETHODCALLTYPE put_Theme(INT32) = 0;
};
MIDL_INTERFACE("5632D76C-0B74-5B52-AA33-80262068AEB2") BackdropController : IInspectable {
    virtual HRESULT STDMETHODCALLTYPE SetTargetWithWindowId(WindowId, IInspectable*, boolean*) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetTargetWithCoreWindow(IInspectable*, IInspectable*, boolean*) = 0;
};
MIDL_INTERFACE("9C56FE7C-98EB-5F89-AD97-DAD57FC30C8C") BackdropControllerTargets : IInspectable {
    virtual HRESULT STDMETHODCALLTYPE get_State(INT32*) = 0;
    virtual HRESULT STDMETHODCALLTYPE AddSystemBackdropTarget(IInspectable*, boolean*) = 0;
    virtual HRESULT STDMETHODCALLTYPE RemoveAllSystemBackdropTargets() = 0;
    virtual HRESULT STDMETHODCALLTYPE RemoveSystemBackdropTarget(IInspectable*, boolean*) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetSystemBackdropConfiguration(IInspectable*) = 0;
    virtual HRESULT STDMETHODCALLTYPE add_StateChanged(IUnknown*, INT64*) = 0;
    virtual HRESULT STDMETHODCALLTYPE remove_StateChanged(INT64) = 0;
};
